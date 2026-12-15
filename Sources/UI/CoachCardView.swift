import SwiftUI
import WingsuitCore

extension Color {
    init(wingsuitRGBA raw: String, fallback: Color = .clear) {
        if let parsed = RGBAValue.parse(raw) {
            self = Color(.sRGB, red: parsed.red, green: parsed.green, blue: parsed.blue, opacity: parsed.alpha)
        } else {
            self = fallback
        }
    }
}

public struct CoachCardView: View {
    public let card: CoachCard
    public let tokens: DesignTokens
    public let now: Date

    public init(card: CoachCard, tokens: DesignTokens, now: Date) {
        self.card = card
        self.tokens = tokens
        self.now = now
    }

    public var body: some View {
        let elapsed = max(0, now.timeIntervalSince(card.createdAt))
        let remaining = max(0, card.ttlSeconds - elapsed)
        let progress = card.ttlSeconds > 0 ? min(1.0, remaining / card.ttlSeconds) : 0.0
        let opacity = remaining < 0.8 ? max(0.0, remaining / 0.8) : 1.0
        let accent = Color(wingsuitRGBA: card.accentHex, fallback: Color(wingsuitRGBA: tokens.colors.accent.coachViolet))

        let visibleBullets = Array(card.bullets.prefix(3))

        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Circle()
                    .fill(accent)
                    .frame(width: 6, height: 6)
                Text(card.title)
                    .font(.system(size: tokens.typography.coachCardTitle.sizePt, weight: .semibold))
                    .foregroundStyle(Color(wingsuitRGBA: tokens.colors.text.primary, fallback: .white))
                    .lineLimit(1)
                Spacer(minLength: 4)
            }

            if let subtitle = card.subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Color(wingsuitRGBA: tokens.colors.text.secondary, fallback: .gray))
                    .lineLimit(1)
            }

            if visibleBullets.count == 1, let single = visibleBullets.first {
                Text(single)
                    .font(.system(size: tokens.typography.coachCardBody.sizePt, weight: .regular))
                    .lineSpacing(max(0, (tokens.typography.coachCardBody.lineHeight ?? 14) - tokens.typography.coachCardBody.sizePt))
                    .foregroundStyle(Color(wingsuitRGBA: tokens.colors.text.primary, fallback: .white))
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !visibleBullets.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(visibleBullets.enumerated()), id: \.offset) { _, bullet in
                        HStack(alignment: .top, spacing: 5) {
                            Text("•")
                                .font(.system(size: tokens.typography.coachCardBody.sizePt, weight: .bold))
                                .foregroundStyle(accent)
                            Text(bullet)
                                .font(.system(size: tokens.typography.coachCardBody.sizePt, weight: .regular))
                                .lineSpacing(max(0, (tokens.typography.coachCardBody.lineHeight ?? 14) - tokens.typography.coachCardBody.sizePt))
                                .foregroundStyle(Color(wingsuitRGBA: tokens.colors.text.primary, fallback: .white))
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.08))
                    Capsule()
                        .fill(accent.opacity(0.75))
                        .frame(width: geo.size.width * progress)
                }
            }
            .frame(height: 2)
        }
        .padding(tokens.geometry.coachCard.paddingPt)
        .frame(width: tokens.geometry.coachCard.widthPt, alignment: .leading)
        .frame(maxHeight: tokens.geometry.coachCard.maxHeightPt)
        .background(
            RoundedRectangle(cornerRadius: tokens.geometry.coachCard.cornerRadiusPt, style: .continuous)
                .fill(Color(wingsuitRGBA: tokens.colors.surface.cardBackground, fallback: Color.black.opacity(0.86)))
        )
        .overlay(
            RoundedRectangle(cornerRadius: tokens.geometry.coachCard.cornerRadiusPt, style: .continuous)
                .strokeBorder(accent.opacity(0.45), lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(0.4), radius: 12, x: 0, y: 5)
        .opacity(opacity)
    }
}

public struct CoachCardStackView: View {
    public let cards: [CoachCard]
    public let tokens: DesignTokens
    public let now: Date

    public init(cards: [CoachCard], tokens: DesignTokens, now: Date) {
        self.cards = cards
        self.tokens = tokens
        self.now = now
    }

    public var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            ForEach(cards) { card in
                CoachCardView(card: card, tokens: tokens, now: now)
            }
        }
        .padding(.top, 52)
        .padding(.trailing, tokens.geometry.coachCard.screenEdgeMarginPt)
    }
}
