import Foundation

/// How much the compiler is allowed to change what the user said.
///
/// The dial exists because the right amount of editing depends on where the text is going:
/// a shell command must survive untouched, a Slack message wants light cleanup, and a request
/// to a coding agent benefits from being restructured into goal, context, constraints and
/// verification. Research on rewriting spoken text is clear that over-editing is the common
/// failure, so the compiler always picks the lowest level that does the job.
enum EditLevel: String, Codable, Sendable, CaseIterable, Comparable {
    /// Return exactly what was said.
    case verbatim
    /// Fillers, punctuation, casing, self-corrections. Word order preserved.
    case light
    /// Also reorder into a clear sequence, merge repeats, make spoken lists into lists.
    case medium
    /// Restructure into the destination's anatomy, using only spoken material.
    case full
    /// FULL, and also name what the speaker described in the terms an engineer would use:
    /// "the top bar jumps when the page loads" becomes "layout shift in the header on load".
    /// Reached only by saying "technical mode" (or "make it technical", "translate to
    /// technical") at the start: it is the one level allowed to replace the speaker's words,
    /// so it is never chosen for them, never a destination's default and not on the Tab cycle.
    case technical

    var displayName: String {
        switch self {
        case .verbatim: "Verbatim"
        case .light: "Light"
        case .medium: "Organised"
        case .full: "Compiled"
        case .technical: "Technical"
        }
    }

    var summary: String {
        switch self {
        case .verbatim: "Exactly what you said"
        case .light: "Fillers and punctuation cleaned up"
        case .medium: "Reordered and organised"
        case .full: "Restructured as a prompt"
        case .technical: "Restructured, in technical terms"
        }
    }

    private var order: Int {
        switch self {
        case .verbatim: 0
        case .light: 1
        case .medium: 2
        case .full: 3
        case .technical: 4
        }
    }

    static func < (lhs: EditLevel, rhs: EditLevel) -> Bool {
        lhs.order < rhs.order
    }

    /// One step down, for the guardrail retry. Verbatim is the floor.
    var lowered: EditLevel {
        switch self {
        case .verbatim, .light: .verbatim
        case .medium: .light
        case .full: .medium
        case .technical: .full
        }
    }

    /// The levels Tab, ⇧Tab, the number keys and a destination's default choose between.
    /// Technical is left out: it is asked for by voice, never picked for the speaker.
    static let cycle: [EditLevel] = [.verbatim, .light, .medium, .full]

    /// Next level when the user presses Tab in the HUD, wrapping around.
    var cycled: EditLevel {
        switch self {
        case .verbatim: .light
        case .light: .medium
        case .medium: .full
        case .full, .technical: .verbatim
        }
    }
}
