import Foundation
@testable import GiovChat
import GiovChatCore
import Testing

private let block = GiovNpsBlock(requestId: "r", closesAt: 1000)

@Suite struct NpsCardModelTests {
    @Test func pendingToAnsweredToChangedToClosed() {
        var model = GiovNpsCardModel()
        #expect(model.card(block: block, now: 0) == .form(selected: nil, comment: "", canCancel: false))
        #expect(model.beginSend() == nil, "nothing picked yet")

        model.select(0)
        #expect(model.selected == 0, "a score of 0 is a real choice")
        model.select(9)
        model.setComment("  Quick answer ")
        let choice = model.beginSend()
        #expect(choice?.score == 9 && choice?.comment == "Quick answer", "the comment is trimmed")
        #expect(model.sending)
        #expect(model.beginSend() == nil, "one answer at a time")
        model.select(1)
        #expect(model.selected == 9, "the scale is off while sending")

        var answered = block
        answered.score = 9
        answered.comment = "Quick answer"
        model.sent()
        #expect(model.card(block: answered, now: 0) == .answered(score: 9, comment: "Quick answer", canChange: true))
        model.beginEditing(from: answered)
        #expect(model.card(block: answered, now: 0) == .form(selected: 9, comment: "Quick answer", canCancel: true))
        model.cancelEditing()
        #expect(model.card(block: answered, now: 0) == .answered(score: 9, comment: "Quick answer", canChange: true))
        #expect(model.card(block: answered, now: 1000) == .answered(score: 9, comment: "Quick answer", canChange: false), "past closesAt")
    }

    @Test func outOfRangeScoresAreIgnoredAndABlankCommentIsLeftOut() {
        var model = GiovNpsCardModel()
        model.select(11)
        model.select(-1)
        #expect(model.selected == nil)
        model.select(5)
        model.setComment("   ")
        #expect(model.beginSend()?.comment == nil)
        var long = GiovNpsCardModel()
        long.setComment(String(repeating: "x", count: 1500))
        #expect(long.comment.utf16.count == 1000)
    }

    @Test func aFailedSendKeepsTheChoiceAndAClosedRefusalLocksTheCard() {
        var model = GiovNpsCardModel()
        model.select(6)
        model.setComment("slow")
        _ = model.beginSend()
        model.failed(.retry)
        #expect(!model.sending && model.editing)
        #expect(model.card(block: block, now: 0) == .form(selected: 6, comment: "slow", canCancel: false))
        _ = model.beginSend()
        #expect(model.failure == nil, "a new try clears the message")
        model.failed(.rateLimited(retryAfterSeconds: 12))
        #expect(model.failure == .rateLimited(retryAfterSeconds: 12))
        model.failed(.closed)
        #expect(model.card(block: block, now: 0) == .closed)
        var gone = GiovNpsCardModel()
        gone.select(3)
        _ = gone.beginSend()
        gone.failed(.notFound)
        #expect(gone.card(block: block, now: 0) == .closed)
    }
}
