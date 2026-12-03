#if canImport(SwiftUI) && canImport(ImageIO)
import GiovChatCore
import SwiftUI

// The NPS survey card (an `nps` block): the scores 0 to 10, an optional comment and Send; "Thanks" with the score
// afterwards, which the visitor may change until the window closes. All decisions live in Presentation/NpsPresentation.swift
// and GiovChatCore/Nps.swift; this view only draws them.

private func giovNpsNowMs() -> Int { Int((Date().timeIntervalSince1970 * 1000).rounded()) }

@MainActor
struct GiovNpsCard: View {
    let block: GiovNpsBlock
    let look: GiovLook
    /// Answers the card; throws the controller's ``GiovChatError``.
    let onAnswer: (Int, String?) async throws -> Void

    @State private var model = GiovNpsCardModel()
    @State private var now = giovNpsNowMs()

    var body: some View {
        let strings = look.strings.nps
        let rating = look.strings.rating
        let card = model.card(block: block, now: now)
        Group {
            switch card {
            case .closed:
                Text(strings.closed)
                    .font(.footnote)
                    .foregroundColor(look.secondaryText)
            case .answered(let score, let comment, let canChange):
                answered(score: score, comment: comment, canChange: canChange, strings: strings, rating: rating)
            case .form(let selected, _, let canCancel):
                form(selected: selected, canCancel: canCancel, strings: strings, rating: rating)
            }
        }
        // Read-only from `closesAt` on, without waiting for another update.
        .task(id: block.closesAt) {
            while !Task.isCancelled {
                let wait = block.closesAt - giovNpsNowMs()
                if wait <= 0 {
                    now = giovNpsNowMs()
                    return
                }
                try? await Task.sleep(nanoseconds: UInt64(min(wait, 3_600_000)) * 1_000_000)
                now = giovNpsNowMs()
            }
        }
    }

    private func answered(score: Int, comment: String?, canChange: Bool, strings: GiovNpsStrings, rating: GiovRatingStrings) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(strings.thanks(score))
                .font(.subheadline.weight(.semibold))
                .foregroundColor(look.text)
            if let comment, !comment.isEmpty {
                Text(comment)
                    .font(.footnote)
                    .foregroundColor(look.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if canChange {
                Button(rating.change) { model.beginEditing(from: block) }
                    .font(.footnote.weight(.semibold))
                    .frame(minHeight: 44, alignment: .leading)
                    .disabled(model.sending)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(rating.yourRating): \(strings.scoreLabel(score))")
    }

    private func form(selected: Int?, canCancel: Bool, strings: GiovNpsStrings, rating: GiovRatingStrings) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 44), spacing: 4)], alignment: .leading, spacing: 4) {
                    ForEach(giovNpsScores, id: \.self) { score in
                        let on = selected == score
                        Button {
                            model.select(score)
                        } label: {
                            Text(String(score))
                                .font(.subheadline.weight(on ? .bold : .regular))
                                .foregroundColor(on ? look.primary : look.text)
                                .frame(minWidth: 44, minHeight: 44)
                                .background(Capsule().fill(on ? look.primary.opacity(0.14) : Color.clear))
                                .overlay(Capsule().stroke(on ? look.primary : look.inputBorder, lineWidth: on ? 2 : 1))
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(strings.scoreLabel(score))
                        .accessibilityAddTraits(on ? [.isSelected] : [])
                    }
                }
                // The ends of the scale are spoken once, by the group's name.
                HStack {
                    Text(strings.low)
                    Spacer()
                    Text(strings.high)
                }
                .font(.caption)
                .foregroundColor(look.secondaryText)
                .accessibilityHidden(true)
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(strings.scale)
            TextField(
                rating.commentPlaceholder,
                text: Binding(get: { model.comment }, set: { model.setComment($0) }),
                axis: .vertical
            )
            .lineLimit(2...4)
            .font(.subheadline)
            .foregroundColor(look.text)
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 12).fill(look.inputFill))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(look.inputBorder, lineWidth: 1))
            .accessibilityLabel(rating.commentPlaceholder)
            if let failure = model.failure, let text = rating.describe(failure) {
                Text(text)
                    .font(.footnote)
                    .foregroundColor(look.error)
                    .onAppear { giovAnnounce(text) }
            }
            HStack(spacing: 8) {
                Button(action: send) {
                    Text(rating.send)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(look.onButton)
                        .padding(.horizontal, 18)
                        .frame(minHeight: 44)
                        .background(Capsule().fill(look.button))
                }
                .buttonStyle(.plain)
                .disabled(selected == nil || model.sending)
                .opacity(selected == nil || model.sending ? 0.4 : 1)
                if canCancel {
                    Button(rating.cancel) { model.cancelEditing() }
                        .font(.subheadline)
                        .frame(minHeight: 44)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(strings.scale)
    }

    private func send() {
        guard let choice = model.beginSend() else { return }
        let answer = onAnswer
        Task {
            do {
                try await answer(choice.score, choice.comment)
                model.sent()
            } catch {
                model.failed((error as? GiovChatError)?.npsFailure ?? .retry)
            }
        }
    }
}
#endif
