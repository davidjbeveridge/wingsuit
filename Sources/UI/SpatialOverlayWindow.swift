import AppKit
import Combine
import SwiftUI
import WingsuitCore

@MainActor
public final class SpatialOverlayModel: ObservableObject {
    @Published public var overlays: [OverlayItem] = []
    @Published public var coachCards: [CoachCard] = []
    @Published public var screenQuartzOrigin: CGPoint = .zero
    public let tokens: DesignTokens

    public init(tokens: DesignTokens = .load()) {
        self.tokens = tokens
    }

    public func pruneExpired(now: Date = Date()) {
        overlays.removeAll { now.timeIntervalSince($0.createdAt) >= $0.ttlSeconds }
        coachCards.removeAll { now.timeIntervalSince($0.createdAt) >= $0.ttlSeconds }
    }
}

public struct SpatialOverlayView: View {
    @ObservedObject public var model: SpatialOverlayModel

    public init(model: SpatialOverlayModel) {
        self.model = model
    }

    public var body: some View {
        if model.overlays.isEmpty && model.coachCards.isEmpty {
            Color.clear
        } else {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
            let now = context.date
            let activeOverlays = model.overlays.filter { now.timeIntervalSince($0.createdAt) < $0.ttlSeconds }
            let activeCards = model.coachCards.filter { now.timeIntervalSince($0.createdAt) < $0.ttlSeconds }

            ZStack(alignment: .topTrailing) {
                Canvas { graphicsContext, _ in
                    let strokeWidth = model.tokens.geometry.spatialOverlay.ringStrokeWidthPt
                    let cornerRadius = model.tokens.geometry.spatialOverlay.ringCornerRadiusPt
                    let pulsePeriod = max(0.3, Double(model.tokens.geometry.spatialOverlay.pulseDurationMs) / 1000.0)

                    for item in activeOverlays {
                        let age = max(0, now.timeIntervalSince(item.createdAt))
                        let remaining = max(0, item.ttlSeconds - age)
                        let fade = remaining < 0.5 ? max(0.0, remaining / 0.5) : 1.0
                        let pulse = 0.5 + 0.5 * sin((age / pulsePeriod) * 2.0 * .pi)
                        let color = Color(wingsuitRGBA: item.colorHex, fallback: .cyan)

                        let localRect = CGRect(
                            x: item.bounds.x - model.screenQuartzOrigin.x,
                            y: item.bounds.y - model.screenQuartzOrigin.y,
                            width: item.bounds.width,
                            height: item.bounds.height
                        )

                        switch item.kind {
                        case .box:
                            let path = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                                .path(in: localRect)
                            graphicsContext.fill(path, with: .color(color.opacity(0.08 * fade)))
                            graphicsContext.stroke(
                                path,
                                with: .color(color.opacity((0.65 + 0.35 * pulse) * fade)),
                                lineWidth: strokeWidth
                            )

                        case .ring:
                            let radius = max(18.0, min(localRect.width, localRect.height) * 0.5) + CGFloat(pulse) * 4.0
                            let ringRect = CGRect(
                                x: localRect.midX - radius,
                                y: localRect.midY - radius,
                                width: radius * 2.0,
                                height: radius * 2.0
                            )
                            let path = Circle().path(in: ringRect)
                            graphicsContext.stroke(
                                path,
                                with: .color(color.opacity((0.7 + 0.3 * pulse) * fade)),
                                lineWidth: strokeWidth
                            )

                        case .callout:
                            let path = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                                .path(in: localRect)
                            graphicsContext.stroke(
                                path,
                                with: .color(color.opacity(0.9 * fade)),
                                style: StrokeStyle(lineWidth: strokeWidth)
                            )

                        case .arrow:
                            let boxPath = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                                .path(in: localRect)
                            graphicsContext.fill(boxPath, with: .color(color.opacity(0.08 * fade)))
                            graphicsContext.stroke(
                                boxPath,
                                with: .color(color.opacity((0.75 + 0.25 * pulse) * fade)),
                                style: StrokeStyle(lineWidth: strokeWidth, dash: [6, 4])
                            )
                            if let origin = item.fromPoint {
                                let start = CGPoint(
                                    x: origin.x - model.screenQuartzOrigin.x,
                                    y: origin.y - model.screenQuartzOrigin.y
                                )
                                let end = CGPoint(x: localRect.midX, y: localRect.midY)
                                let dx = end.x - start.x
                                let dy = end.y - start.y
                                let dist = hypot(dx, dy)
                                if dist > 12 {
                                    var line = Path()
                                    line.move(to: start)
                                    line.addLine(to: end)
                                    let dashPhase = CGFloat(-age * 42.0)
                                    graphicsContext.stroke(
                                        line,
                                        with: .color(color.opacity(0.88 * fade)),
                                        style: StrokeStyle(lineWidth: 2.0, lineCap: .round, dash: [7, 5], dashPhase: dashPhase)
                                    )
                                    let originDot = Circle().path(in: CGRect(x: start.x - 3.5, y: start.y - 3.5, width: 7, height: 7))
                                    graphicsContext.fill(originDot, with: .color(color.opacity(0.85 * fade)))

                                    let angle = atan2(dy, dx)
                                    let headLen: CGFloat = 10
                                    let spread: CGFloat = .pi / 6.5
                                    var head = Path()
                                    head.move(to: end)
                                    head.addLine(to: CGPoint(x: end.x - headLen * cos(angle - spread), y: end.y - headLen * sin(angle - spread)))
                                    head.addLine(to: CGPoint(x: end.x - headLen * cos(angle + spread), y: end.y - headLen * sin(angle + spread)))
                                    head.closeSubpath()
                                    graphicsContext.fill(head, with: .color(color.opacity(0.95 * fade)))
                                }
                            }
                        }

                        if let label = item.label, !label.isEmpty {
                            let tagOrigin = CGPoint(x: localRect.minX, y: max(8, localRect.minY - 24))
                            let text = Text(label)
                                .font(.system(size: model.tokens.typography.overlayNodeTag.sizePt, weight: .medium, design: .monospaced))
                                .foregroundColor(.white)
                            let resolved = graphicsContext.resolve(text)
                            let measured = resolved.measure(in: CGSize(width: 320, height: 24))
                            let tagRect = CGRect(
                                x: tagOrigin.x,
                                y: tagOrigin.y,
                                width: measured.width + 14,
                                height: measured.height + 6
                            )
                            let tagBg = RoundedRectangle(cornerRadius: 6, style: .continuous).path(in: tagRect)
                            graphicsContext.fill(tagBg, with: .color(color.opacity(0.92 * fade)))
                            graphicsContext.draw(
                                resolved,
                                at: CGPoint(x: tagRect.midX, y: tagRect.midY),
                                anchor: .center
                            )
                        }
                    }
                }

                if !activeCards.isEmpty {
                    CoachCardStackView(cards: activeCards, tokens: model.tokens, now: now)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

/// Full-screen click-through transparent `NSWindow` (`ignoresMouseEvents = true`, `sharingType` controlled by Mode).
@MainActor
public final class SpatialOverlayWindow: NSWindow {
    public let model: SpatialOverlayModel
    private let eventBus: EventBus
    private var eventTask: Task<Void, Never>?
    private var pruneTask: Task<Void, Never>?

    public init(eventBus: EventBus, tokens: DesignTokens = .load()) {
        self.model = SpatialOverlayModel(tokens: tokens)
        self.eventBus = eventBus

        let targetScreen = NSScreen.main ?? NSScreen.screens.first
        let frame = targetScreen?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        super.init(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )

        self.isOpaque = false
        self.backgroundColor = .clear
        self.ignoresMouseEvents = true
        self.hasShadow = false
        self.level = .screenSaver
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        self.sharingType = .none

        updateScreenGeometry(for: targetScreen)
        self.contentView = NSHostingView(rootView: SpatialOverlayView(model: model))

        subscribeToEvents()
        self.pruneTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self else { break }
                if !self.model.overlays.isEmpty || !self.model.coachCards.isEmpty {
                    self.model.pruneExpired()
                    if self.model.overlays.isEmpty && self.model.coachCards.isEmpty {
                        self.orderOut(nil)
                    }
                }
            }
        }
    }

    deinit {
        eventTask?.cancel()
        pruneTask?.cancel()
    }

    public func setScreenshareVisible(_ visible: Bool) {
        sharingType = visible ? .readOnly : .none
    }

    public func updateScreenGeometry(for screen: NSScreen?) {
        guard let screen = screen ?? NSScreen.main ?? NSScreen.screens.first else { return }
        setFrame(screen.frame, display: true)
        let primaryMaxY = NSScreen.screens.first?.frame.maxY ?? screen.frame.maxY
        model.screenQuartzOrigin = CGPoint(
            x: screen.frame.minX,
            y: primaryMaxY - screen.frame.maxY
        )
    }

    private func subscribeToEvents() {
        let stream = eventBus.subscribe()
        eventTask = Task { @MainActor [weak self] in
            for await event in stream {
                guard let self else { break }
                switch event {
                case .overlayPush(let item):
                    self.model.overlays.append(item)
                    if self.model.overlays.count > 24 {
                        self.model.overlays.removeFirst(self.model.overlays.count - 24)
                    }
                    self.orderFrontRegardless()
                case .coachCardPush(let card):
                    self.model.coachCards.append(card)
                    if self.model.coachCards.count > 2 {
                        self.model.coachCards.removeFirst(self.model.coachCards.count - 2)
                    }
                    self.orderFrontRegardless()
                case .hudClear, .hardAbortTriggered:
                    self.model.overlays.removeAll()
                    self.model.coachCards.removeAll()
                    self.orderOut(nil)
                case .screenshareVisibilityChanged(let visible):
                    self.setScreenshareVisible(visible)
                case .modeChanged(let mode):
                    self.setScreenshareVisible(mode.hud.visibleInScreenshare)
                default:
                    break
                }
            }
        }
    }
}
