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

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle()
                    .fill(accent)
                    .frame(width: 7, height: 7)
                Text(card.title)
                    .font(.system(size: tokens.geometry.coachCard.widthPt > 0 ? tokens.typography.coachCardTitle.sizePt : 13, weight: .semibold))
                    .foregroundStyle(Color(wingsuitRGBA: tokens.colors.text.primary, fallback: .white))
                Spacer()
                Text("HIDDEN")
                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .foregroundStyle(accent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(accent.opacity(0.16), in: Capsule())
            }

            if let subtitle = card.subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color(wingsuitRGBA: tokens.colors.text.secondary, fallback: .gray))
            }

            Divider()
                .overlay(Color(wingsuitRGBA: tokens.colors.surface.borderHairline, fallback: .white.opacity(0.14)))

            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(card.bullets.enumerated()), id: \.offset) { _, bullet in
                    HStack(alignment: .top, spacing: 8) {
                        Text("•")
                            .font(.system(size: tokens.typography.coachCardBody.sizePt, weight: .bold))
                            .foregroundStyle(accent)
                        Text(bullet)
                            .font(.system(size: tokens.typography.coachCardBody.sizePt, weight: .regular))
                            .lineSpacing(max(0, (tokens.typography.coachCardBody.lineHeight ?? 16) - tokens.typography.coachCardBody.sizePt))
                            .foregroundStyle(Color(wingsuitRGBA: tokens.colors.text.primary, fallback: .white))
                            .fixedSize(horizontal: false, vertical: true)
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
            .frame(height: 2.5)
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
                .strokeBorder(accent.opacity(0.55), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.45), radius: 20, x: 0, y: 10)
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
        VStack(alignment: .trailing, spacing: 12) {
            ForEach(cards) { card in
                CoachCardView(card: card, tokens: tokens, now: now)
            }
        }
        .padding(.top, 64)
        .padding(.trailing, tokens.geometry.coachCard.screenEdgeMarginPt)
    }
}
