import Foundation

// The NPS survey (docs/protocol/README.md, "NPS survey"): after a conversation is closed the workspace may ask "How
// likely are you to recommend us?" with an `nps` block, answered with `POST /conversations/{id}/nps` (0 to 10, optional
// comment). A card takes answers for 7 days after it was sent; after the first answer it can be changed for 24 hours.
// Like the rating card, everything here is plain data and pure functions; the SwiftUI card only draws a
// ``GiovNpsCardState``.

/// The scores of the NPS card, `0` (not at all likely) to `10` (extremely likely).
public let giovNpsScores = Array(0...10)

/// The longest comment the server takes.
public let giovNpsCommentMaxLength = 1000

/// An `nps` block of a message: the survey, with the visitor's answer once given.
public struct GiovNpsBlock: Sendable, Equatable {
    public var requestId: String
    /// When the card stops accepting answers or changes, Unix milliseconds. The server decides.
    public var closesAt: Int
    /// 0 to 10 once the visitor has answered.
    public var score: Int?
    public var comment: String?

    public init(requestId: String, closesAt: Int, score: Int? = nil, comment: String? = nil) {
        self.requestId = requestId
        self.closesAt = closesAt
        self.score = score
        self.comment = comment
    }

    /// `open` (can be answered or changed) or `closed` (read-only) at `now`.
    public func phase(at now: Int) -> GiovRatingPhase {
        now < closesAt ? .open : .closed
    }

    /// The block from a message's `blocks` entry; nil when it is not a usable nps block.
    static func fromJSON(_ json: JSONValue?) -> GiovNpsBlock? {
        let map = json.object
        guard map.at("type").string == "nps",
              let requestId = map.at("requestId").nonEmpty,
              let closesAt = map.at("closesAt").int, closesAt > 0
        else { return nil }
        let score = validNpsScore(map.at("score"))
        return GiovNpsBlock(requestId: requestId, closesAt: closesAt, score: score, comment: score == nil ? nil : map.at("comment").nonEmpty)
    }
}

func validNpsScore(_ value: JSONValue?) -> Int? {
    guard let score = value.int, (0...10).contains(score), value.number == Double(score) else { return nil }
    return score
}

/// What the server stored for an answer (`POST /conversations/{id}/nps`).
public struct GiovNpsResult: Sendable, Equatable {
    public var requestId: String
    public var score: Int
    public var comment: String?
    public var closesAt: Int
    /// Unix milliseconds.
    public var answeredAt: Int

    public init(requestId: String, score: Int, comment: String?, closesAt: Int, answeredAt: Int) {
        self.requestId = requestId
        self.score = score
        self.comment = comment
        self.closesAt = closesAt
        self.answeredAt = answeredAt
    }

    static func fromJSON(_ json: [String: JSONValue], now: Int) -> GiovNpsResult? {
        guard let requestId = json.at("requestId").nonEmpty,
              let score = validNpsScore(json["score"]),
              let closesAt = json.at("closesAt").int
        else { return nil }
        return GiovNpsResult(requestId: requestId, score: score, comment: json.at("comment").nonEmpty, closesAt: closesAt, answeredAt: json.at("answeredAt").int ?? now)
    }
}

/// Sets the answer and deadline on the card `requestId` names; other messages stay as they are.
func patchNps(_ messages: [GiovMessage], requestId: String, closesAt: Int, score: Int?, comment: String?) -> [GiovMessage] {
    messages.map { message in
        guard var block = message.nps, block.requestId == requestId else { return message }
        block.closesAt = closesAt
        block.score = score
        block.comment = comment
        var next = message
        next.nps = block
        return next
    }
}

extension GiovChatError {
    /// This failure as the NPS card sees it: `nps_closed` and `request_not_found` make the card read-only (``GiovRatingFailure/closed``),
    /// `invalid_nps` is ``GiovRatingFailure/invalid``, a rate limit carries its pause, anything else lets the visitor try again.
    public var npsFailure: GiovRatingFailure {
        switch code {
        case "nps_closed", "request_not_found": return .closed
        case "invalid_nps": return .invalid
        default: break
        }
        if kind == .rateLimited { return .rateLimited(retryAfterSeconds: retryAfterSeconds ?? 30) }
        return .retry
    }
}

/// What the NPS card draws, worked out from the block, the clock and the visitor's local choices. Pure.
public enum GiovNpsCardState: Sendable, Equatable {
    /// The 0 to 10 scale and the comment field. `canCancel` when an earlier answer exists to go back to.
    case form(selected: Int?, comment: String, canCancel: Bool)
    /// "Thanks" with the score and comment; `canChange` while the window is open.
    case answered(score: Int, comment: String?, canChange: Bool)
    /// Read-only without an answer: "This survey has closed."
    case closed

    public static func make(
        block: GiovNpsBlock,
        now: Int,
        editing: Bool = false,
        selected: Int? = nil,
        comment: String = "",
        lock: GiovRatingFailure? = nil
    ) -> GiovNpsCardState {
        let locked = lock == .closed
        let open = block.phase(at: now) == .open && !locked
        if let score = block.score, !editing || !open {
            return .answered(score: score, comment: block.comment, canChange: open)
        }
        if !open { return .closed }
        return .form(selected: selected, comment: comment, canCancel: block.score != nil)
    }

    /// The score to move to after an arrow key (or VoiceOver adjustment): wraps around 0 to 10.
    public static func step(from current: Int?, by delta: Int) -> Int {
        ((current ?? 0) + delta + 11) % 11
    }

    /// `comment` cut to the server's limit (UTF-16 units, as the server counts), never splitting a character.
    public static func clampComment(_ text: String) -> String {
        guard text.utf16.count > giovNpsCommentMaxLength else { return text }
        var units = 0
        var end = text.startIndex
        for index in text.indices {
            let next = text.index(after: index)
            units += text.utf16.distance(from: index, to: next)
            if units > giovNpsCommentMaxLength { break }
            end = next
        }
        return String(text[..<end])
    }
}

/// The text of the NPS card (the buttons reuse ``GiovRatingStrings``), in the same five languages as ``GiovChatStrings``.
public struct GiovNpsStrings: Sendable {
    /// The scale's accessible name.
    public var scale: String
    public var low: String
    public var high: String
    public var closed: String
    /// The accessible label of score n, e.g. "7 out of 10".
    public var scoreLabel: @Sendable (Int) -> String
    /// "Thanks · 7/10".
    public var thanks: @Sendable (Int) -> String

    public init(
        scale: String,
        low: String,
        high: String,
        closed: String,
        scoreLabel: @escaping @Sendable (Int) -> String,
        thanks: @escaping @Sendable (Int) -> String
    ) {
        self.scale = scale
        self.low = low
        self.high = high
        self.closed = closed
        self.scoreLabel = scoreLabel
        self.thanks = thanks
    }

    public static let en = GiovNpsStrings(
        scale: "How likely are you to recommend us, from 0 to 10",
        low: "Not at all likely",
        high: "Extremely likely",
        closed: "This survey has closed.",
        scoreLabel: { "\($0) out of 10" },
        thanks: { "Thanks · \($0)/10" }
    )

    public static let fr = GiovNpsStrings(
        scale: "Quelle est la probabilité que vous nous recommandiez, de 0 à 10",
        low: "Pas du tout probable",
        high: "Extrêmement probable",
        closed: "Ce sondage est terminé.",
        scoreLabel: { "\($0) sur 10" },
        thanks: { "Merci · \($0)/10" }
    )

    public static let es = GiovNpsStrings(
        scale: "¿Qué probabilidad hay de que nos recomiendes, de 0 a 10?",
        low: "Nada probable",
        high: "Muy probable",
        closed: "Esta encuesta ha terminado.",
        scoreLabel: { "\($0) de 10" },
        thanks: { "Gracias · \($0)/10" }
    )

    public static let pt = GiovNpsStrings(
        scale: "Qual a probabilidade de você nos recomendar, de 0 a 10",
        low: "Nada provável",
        high: "Extremamente provável",
        closed: "Esta pesquisa foi encerrada.",
        scoreLabel: { "\($0) de 10" },
        thanks: { "Obrigado · \($0)/10" }
    )

    public static let de = GiovNpsStrings(
        scale: "Wie wahrscheinlich ist es, dass du uns weiterempfiehlst, von 0 bis 10",
        low: "Überhaupt nicht wahrscheinlich",
        high: "Äußerst wahrscheinlich",
        closed: "Diese Umfrage ist beendet.",
        scoreLabel: { "\($0) von 10" },
        thanks: { "Danke · \($0)/10" }
    )
}
