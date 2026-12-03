import Foundation
import GiovChatCore

// The NPS card's local state, without any UI framework, so the whole life of a card is tested on every platform. The
// SwiftUI view (Views/NpsViews.swift) only draws these values.

/// What the visitor has done to one NPS card on this device: the unsent choice, "Change", the answer on its way and
/// a refusal. ``card(block:now:)`` turns it into what is drawn.
struct GiovNpsCardModel: Sendable, Equatable {
    var selected: Int?
    var comment = ""
    var editing = false
    /// An answer is on its way (the card already shows it; the scale and Send are off).
    var sending = false
    /// Read-only after a refusal (`nps_closed`, `request_not_found`).
    var lock: GiovRatingFailure?
    /// The failure to show above Send (retry), if any.
    var failure: GiovRatingFailure?

    init() {}

    func card(block: GiovNpsBlock, now: Int) -> GiovNpsCardState {
        GiovNpsCardState.make(block: block, now: now, editing: editing, selected: selected, comment: comment, lock: lock)
    }

    /// Picks a score (ignored while sending).
    mutating func select(_ score: Int) {
        guard !sending, giovNpsScores.contains(score) else { return }
        selected = score
    }

    mutating func setComment(_ text: String) {
        comment = GiovNpsCardState.clampComment(text)
    }

    /// "Change": back to the form with the earlier answer filled in.
    mutating func beginEditing(from block: GiovNpsBlock) {
        guard !sending else { return }
        selected = block.score
        comment = block.comment ?? ""
        failure = nil
        editing = true
    }

    /// "Cancel": back to the answer.
    mutating func cancelEditing() {
        guard !sending else { return }
        editing = false
        failure = nil
    }

    /// Send: the choice to submit, or nil when nothing is picked or an answer is already on its way.
    mutating func beginSend() -> (score: Int, comment: String?)? {
        guard !sending, let score = selected else { return nil }
        sending = true
        failure = nil
        editing = false
        let text = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        return (score, text.isEmpty ? nil : text)
    }

    /// The server saved the answer.
    mutating func sent() {
        sending = false
        editing = false
        failure = nil
        selected = nil
        comment = ""
    }

    /// The answer was refused: read-only for `closed` (and `notFound`); otherwise the form comes back with the choice
    /// kept and a sentence to show.
    mutating func failed(_ reason: GiovRatingFailure) {
        sending = false
        switch reason {
        case .closed, .notFound, .unsupported, .replaced, .tooManyChanges:
            lock = .closed
            editing = false
            failure = nil
        case .invalid, .rateLimited, .retry:
            editing = true
            failure = reason
        }
    }
}

/// Whether the NPS card of `message` is drawn inline: the host did not turn the built-in cards off.
func giovShowsNpsCard(_ message: GiovMessage, state: GiovChatUiState) -> Bool {
    message.nps != nil && state.showsRatingCard
}
