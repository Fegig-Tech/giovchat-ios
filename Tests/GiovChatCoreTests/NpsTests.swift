import Foundation
@testable import GiovChatCore
import Testing

private let npsSoon = epoch + 3_600_000
private let npsLater = epoch + 86_400_000
private let npsText = "How likely are you to recommend Acme?"

private typealias NpsAnswer = (status: Int, body: [String: Any?], headers: [String: String])

private func npsCard(_ id: String = "n1", request: String = "nreq-1", closesAt: Int = npsSoon, extra: [String: Any?] = [:]) -> [String: Any?] {
    var block: [String: Any?] = ["type": "nps", "requestId": request, "closesAt": closesAt]
    for (key, value) in extra { block[key] = value }
    return [
        "id": id, "role": "agent", "content": npsText, "createdAt": 20, "isAutomated": true,
        "blocks": [block] as [Any?],
    ]
}

private func npsSaved(score: Int, comment: String? = nil, request: String = "nreq-1", closesAt: Int = npsLater) -> NpsAnswer {
    (200, ["requestId": request, "score": score, "comment": comment, "closesAt": closesAt, "answeredAt": epoch] as [String: Any?], [:])
}

@MainActor
private func deliverNps(_ rig: CRig, _ message: [String: Any?]) async {
    rig.socket.receiveRaw(jsonValue(message).serialized)
    await rig.pump()
}

@MainActor
private func npsBlock(_ rig: CRig, _ id: String = "n1") -> GiovNpsBlock? {
    rig.ui.messages.first { $0.id == id }?.nps
}

// MARK: - Parsing and state

@Suite struct NpsParsingTests {
    private func message(_ blocks: [[String: Any?]]) throws -> GiovMessage {
        try #require(GiovMessage.fromJSON(jsonValue([
            "id": "m", "role": "agent", "content": npsText, "createdAt": 5, "blocks": blocks as [Any?],
        ] as [String: Any?])))
    }

    @Test func anNpsBlockIsReadAndAScoreOfZeroIsAnAnswer() throws {
        let answered = try message([["type": "nps", "requestId": "r", "closesAt": 5, "score": 0, "comment": "Meh"]])
        #expect(answered.nps == GiovNpsBlock(requestId: "r", closesAt: 5, score: 0, comment: "Meh"))
        #expect(try message([["type": "nps", "requestId": "r", "closesAt": 5]]).nps == GiovNpsBlock(requestId: "r", closesAt: 5))
    }

    @Test func malformedBlocksAndOutOfRangeScoresAreNotAnswers() throws {
        #expect(try message([["type": "nps", "requestId": "r"]]).nps == nil, "closesAt is required")
        #expect(try message([["type": "nps", "closesAt": 5]]).nps == nil, "requestId is required")
        #expect(try message([["type": "nps", "requestId": "r", "closesAt": 0]]).nps == nil)
        #expect(try message([["type": "nps", "requestId": "r", "closesAt": 5]]).rating == nil, "an nps block is not a rating")
        #expect(try message([["type": "nps", "requestId": "r", "closesAt": 5, "score": 11]]).nps?.score == nil)
        #expect(try message([["type": "nps", "requestId": "r", "closesAt": 5, "score": 4.5]]).nps?.score == nil)
        #expect(try message([["type": "nps", "requestId": "r", "closesAt": 5, "comment": "x"]]).nps?.comment == nil, "a comment without a score is dropped")
    }
}

@Suite struct NpsCardStateTests {
    private let block = GiovNpsBlock(requestId: "r", closesAt: 1000)

    @Test func pendingAnsweredChangedClosed() {
        #expect(GiovNpsCardState.make(block: block, now: 0) == .form(selected: nil, comment: "", canCancel: false))
        var answered = block
        answered.score = 0
        answered.comment = "Meh"
        #expect(GiovNpsCardState.make(block: answered, now: 0) == .answered(score: 0, comment: "Meh", canChange: true))
        #expect(GiovNpsCardState.make(block: answered, now: 0, editing: true, selected: 0, comment: "Meh") == .form(selected: 0, comment: "Meh", canCancel: true))
        #expect(GiovNpsCardState.make(block: answered, now: 1000, editing: true) == .answered(score: 0, comment: "Meh", canChange: false), "past closesAt")
        #expect(GiovNpsCardState.make(block: block, now: 1000) == .closed)
        #expect(GiovNpsCardState.make(block: block, now: 0, lock: .closed) == .closed)
    }

    @Test func theScaleWrapsAndTextIsClamped() {
        #expect(GiovNpsCardState.step(from: 0, by: 1) == 1)
        #expect(GiovNpsCardState.step(from: 10, by: 1) == 0)
        #expect(GiovNpsCardState.step(from: 0, by: -1) == 10)
        #expect(GiovNpsCardState.clampComment(String(repeating: "x", count: 1500)).utf16.count == 1000)
        #expect(GiovNpsCardState.clampComment(String(repeating: "a", count: 999) + "😀") == String(repeating: "a", count: 999))
    }

    @Test func refusalsMapToTheirFailure() {
        func failure(_ status: Int, _ code: String?) -> GiovRatingFailure { GiovChatError.server("x", status: status, code: code).npsFailure }
        #expect(failure(409, "nps_closed") == .closed)
        #expect(failure(404, "request_not_found") == .closed)
        #expect(failure(400, "invalid_nps") == .invalid)
        #expect(failure(500, nil) == .retry)
        #expect(GiovChatError(.rateLimited, "x", status: 429, code: "rate_limited", retryAfterSeconds: 7).npsFailure == .rateLimited(retryAfterSeconds: 7))
    }

    @Test func everyLanguageHasTheNpsText() {
        for code in giovLocales {
            let nps = giovResolveStrings(code).nps
            #expect(!nps.scale.isEmpty && !nps.low.isEmpty && !nps.high.isEmpty && !nps.closed.isEmpty, "\(code) text")
            #expect(nps.scoreLabel(7).contains("7") && nps.scoreLabel(7).contains("10"), "\(code) score")
            #expect(nps.thanks(7).contains("7/10"), "\(code) thanks")
        }
        #expect(GiovNpsStrings.en.thanks(9) == "Thanks · 9/10")
    }
}

// MARK: - The controller

@MainActor
@Suite struct NpsControllerTests {
    @Test func answeringShowsAtOnceSendsTheVisitorTokenAndPatchesTheCard() async throws {
        let rig = CRig()
        await rig.start()
        await rig.begin()
        await deliverNps(rig, npsCard())
        #expect(npsBlock(rig) == GiovNpsBlock(requestId: "nreq-1", closesAt: npsSoon))
        rig.server.npsResponder = { _ in npsSaved(score: 9, comment: "Quick answer") }
        let result = try await rig.controller.submitNps(score: 9, comment: "  Quick answer ", requestId: "nreq-1")
        #expect(result == GiovNpsResult(requestId: "nreq-1", score: 9, comment: "Quick answer", closesAt: npsLater, answeredAt: epoch))
        let sent = try #require(rig.server.to("/conversations/conv-1/nps", "POST").last)
        #expect(sent.json == json(["requestId": "nreq-1", "score": 9, "comment": "Quick answer"]))
        #expect(sent.headers["Authorization"]?.hasPrefix("Bearer visitor-token-") == true)
        #expect(npsBlock(rig) == GiovNpsBlock(requestId: "nreq-1", closesAt: npsLater, score: 9, comment: "Quick answer"))
        await rig.dispose()
    }

    @Test func theOpenCardIsUsedWithoutARequestIdAndZeroCanBeSent() async throws {
        let rig = CRig()
        await rig.start()
        await rig.begin()
        await deliverNps(rig, npsCard())
        rig.server.npsResponder = { request in npsSaved(score: request.json["score"].int ?? -1) }
        try await rig.controller.submitNps(score: 0)
        let sent = try #require(rig.server.to("/conversations/conv-1/nps", "POST").last)
        #expect(sent.json["requestId"].string == "nreq-1")
        #expect(sent.json["score"].int == 0)
        #expect(sent.json["comment"] == nil, "no comment, none sent")
        #expect(npsBlock(rig)?.score == 0)
        await rig.dispose()
    }

    @Test func aFailureRollsBackAndAClosedRefusalMakesTheCardReadOnly() async throws {
        let rig = CRig()
        await rig.start()
        await rig.begin()
        await deliverNps(rig, npsCard())
        rig.server.npsResponder = { _ in (500, ["error": "boom"], [:]) }
        var error = try await expectNpsFailure { try await rig.controller.submitNps(score: 7, comment: "x", requestId: "nreq-1") }
        #expect(error.npsFailure == .retry)
        #expect(npsBlock(rig) == GiovNpsBlock(requestId: "nreq-1", closesAt: npsSoon), "rolled back")
        rig.server.npsResponder = { _ in (409, ["error": "nps_closed"], [:]) }
        error = try await expectNpsFailure { try await rig.controller.submitNps(score: 7, requestId: "nreq-1") }
        #expect(error.code == "nps_closed")
        let block = try #require(npsBlock(rig))
        #expect(block.score == nil)
        #expect(block.phase(at: rig.now + 1) == .closed)
        await rig.dispose()
    }

    @Test func aBadScoreNeverLeavesTheDevice() async throws {
        let rig = CRig()
        await rig.start()
        await rig.begin()
        await deliverNps(rig, npsCard())
        rig.server.npsResponder = { _ in npsSaved(score: 5) }
        for bad in [-1, 11] {
            let error = try await expectNpsFailure { try await rig.controller.submitNps(score: bad, requestId: "nreq-1") }
            #expect(error.code == "invalid_nps")
        }
        #expect(rig.server.to("/conversations/conv-1/nps", "POST").isEmpty)
        await rig.dispose()
    }

    // MARK: Conformance fixture

    /// Replays the visitor side of `Fixtures/06-nps.json` (a copy of docs/protocol/conformance/fixtures) through the SDK's
    /// public API against a server that answers what the fixture expects.
    @Test func fixture06NpsReplays() async throws {
        let url = try #require(Bundle.module.url(forResource: "06-nps", withExtension: "json", subdirectory: "Fixtures"))
        let document = try #require(JSONValue.parse(try Data(contentsOf: url)))
        let steps = try #require(document["steps"].array)
        let requestId = "nreq-fixture-1"
        let vars = ["tenantId": "t", "conversationId": "conv-1", "requestId": requestId]

        func resolve(_ input: JSONValue?) -> JSONValue? {
            guard let value = input else { return nil }
            switch value {
            case .string(let text):
                if text == "<number>" { return .number(Double(npsLater)) }
                if text == "<nonempty>" { return .string(npsText) }
                var out = text
                for (key, replacement) in vars { out = out.replacingOccurrences(of: "{{\(key)}}", with: replacement) }
                return .string(out)
            case .array(let items): return .array(items.map { resolve($0) ?? .null })
            case .object(let map): return .object(map.mapValues { resolve($0) ?? .null })
            default: return value
            }
        }

        let rig = CRig()
        await rig.start()
        await rig.begin("My parcel is late")
        var exercised = 0

        for step in steps {
            if let http = step["http"], http["auth"].string == "agent" {
                // The team closes the conversation: the server pushes the card.
                if http["path"].string?.hasSuffix("/close") == true {
                    await deliverNps(rig, npsCard("msg-nps-1", request: requestId))
                    #expect(npsBlock(rig, "msg-nps-1")?.requestId == requestId)
                    exercised += 1
                }
                continue
            }
            guard let http = step["http"], http["auth"].string == "visitor" else { continue }
            let path = resolve(http["path"]).string ?? ""
            let body = resolve(http["json"]).object
            let expect = resolve(step["expect"]).object
            let status = expect["status"].int ?? 200
            var reply = expect["body"].object
            if status == 200 {
                reply["requestId"] = reply["requestId"] ?? .string(requestId)
                reply["closesAt"] = reply["closesAt"] ?? .number(Double(npsLater))
                reply["answeredAt"] = .number(Double(epoch))
            }
            let answer: NpsAnswer = (status, reply.mapValues { npsFixtureAny($0) }, [:])
            rig.server.npsResponder = { _ in answer }
            let score = body["score"].int ?? 0
            let before = rig.server.requests.count
            do {
                let result = try await rig.controller.submitNps(score: score, comment: body["comment"].string, requestId: body["requestId"].string)
                #expect(status == 200, "\(path) succeeded but the fixture expects \(status)")
                #expect(result.score == reply["score"].int)
                #expect(result.comment == reply["comment"].string)
                let sent = try #require(rig.server.requests.last)
                #expect(sent.method == "POST" && sent.path == path)
                var sentBody = sent.json
                if body["requestId"] == nil { sentBody["requestId"] = nil }
                #expect(sentBody == body, "the SDK sends the fixture's body")
            } catch let error as GiovChatError {
                #expect(status != 200)
                #expect(error.code == reply["error"].string)
                if (0...10).contains(score) { #expect(error.status == status) } else { #expect(rig.server.requests.count == before, "an impossible score stays on the device") }
            }
            exercised += 1
        }
        #expect(npsBlock(rig, "msg-nps-1")?.score == 0, "the card was answered, then changed to 0")
        #expect(exercised >= 6, "the fixture's visitor steps all ran (\(exercised))")
        await rig.dispose()
    }
}

private func npsFixtureAny(_ value: JSONValue) -> Any? {
    switch value {
    case .null: return nil
    case .bool(let flag): return flag
    case .number(let number): return number == number.rounded() ? Int(number) : number
    case .string(let text): return text
    case .array(let items): return items.map { npsFixtureAny($0) }
    case .object(let map): return map.mapValues { npsFixtureAny($0) }
    }
}

/// The ``GiovChatError`` a call throws; records an issue when it does not throw.
@MainActor
private func expectNpsFailure(_ call: @MainActor () async throws -> Void) async throws -> GiovChatError {
    do {
        try await call()
    } catch let error as GiovChatError {
        return error
    }
    Issue.record("expected the call to fail")
    return GiovChatError.server("none", status: 0, code: nil)
}
