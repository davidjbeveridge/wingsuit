import Foundation
import Testing
@testable import WingsuitArbitration
@testable import WingsuitCore

@Suite("CursorArbitration")
struct CursorArbitrationTests {
    @Test("Synthetic events tagged 0x57494E47 are ignored")
    func syntheticEventsAreIgnored() {
        let bus = EventBus()
        let store = RuntimeStateStore()
        let arbitrator = CursorArbitrator(eventBus: bus, stateStore: store)
        let config = SharedCursorConfig(enabled: true)

        _ = arbitrator.beginAgentControl()
        #expect(arbitrator.currentOwner() == .agent)

        let decision = arbitrator.handleIncomingEvent(
            kind: .mouseMoved,
            userData: CursorArbitrator.syntheticEventTag,
            timestamp: Date(),
            config: config
        )
        #expect(decision == .ignoreSynthetic)
        #expect(arbitrator.currentOwner() == .agent)
    }

    @Test("Untagged physical input yields immediately and debounces 1500ms before resuming")
    func physicalHumanInputYieldsAndDebouncesResume() {
        let bus = EventBus()
        let store = RuntimeStateStore()
        let arbitrator = CursorArbitrator(eventBus: bus, stateStore: store)
        let config = SharedCursorConfig(
            enabled: true,
            yieldOnMouseMove: true,
            yieldOnMouseClick: true,
            yieldOnKeyDown: true,
            resumeIdleDebounceMs: 1500
        )

        _ = arbitrator.beginAgentControl()
        let t0 = Date(timeIntervalSince1970: 1000.0)
        let decision = arbitrator.handleIncomingEvent(
            kind: .mouseMoved,
            userData: 0,
            timestamp: t0,
            config: config
        )

        #expect(decision == .yieldToHuman)
        #expect(arbitrator.currentOwner() == .human)
        #expect(arbitrator.isHumanTakeoverActive() == true)

        // 1499ms later: still yielded to human
        #expect(arbitrator.evaluateIdleResume(now: t0.addingTimeInterval(1.499), config: config) == false)
        #expect(arbitrator.currentOwner() == .human)

        // 1500ms later: resumes agent control
        #expect(arbitrator.evaluateIdleResume(now: t0.addingTimeInterval(1.500), config: config) == true)
        #expect(arbitrator.currentOwner() == .agent)
    }

    @Test("Yield flags respect per-mode toggles")
    func yieldFlagsRespectPerModeToggle() {
        let bus = EventBus()
        let store = RuntimeStateStore()
        let arbitrator = CursorArbitrator(eventBus: bus, stateStore: store)
        let config = SharedCursorConfig(
            enabled: true,
            yieldOnMouseMove: false,
            yieldOnMouseClick: true,
            yieldOnKeyDown: false,
            resumeIdleDebounceMs: 1500
        )

        _ = arbitrator.beginAgentControl()
        #expect(
            arbitrator.handleIncomingEvent(kind: .mouseMoved, userData: 0, timestamp: Date(), config: config) == .none
        )
        #expect(arbitrator.currentOwner() == .agent)

        #expect(
            arbitrator.handleIncomingEvent(kind: .leftMouseDown, userData: 0, timestamp: Date(), config: config) == .yieldToHuman
        )
        #expect(arbitrator.currentOwner() == .human)
    }

    @Test("Double Esc within 600ms triggers hard abort")
    func doubleEscWithinWindowTriggersHardAbort() {
        let bus = EventBus()
        let store = RuntimeStateStore()
        let arbitrator = CursorArbitrator(eventBus: bus, stateStore: store)
        let config = SharedCursorConfig(enabled: true)

        let t0 = Date(timeIntervalSince1970: 2000.0)
        let first = arbitrator.handleIncomingEvent(kind: .escapeKeyDown, userData: 0, timestamp: t0, config: config)
        #expect(first == .yieldToHuman)
        #expect(arbitrator.isAborted() == false)

        // Second Esc after 700ms (> 600ms window) does not hard abort
        let late = arbitrator.handleIncomingEvent(kind: .escapeKeyDown, userData: 0, timestamp: t0.addingTimeInterval(0.700), config: config)
        #expect(late == .yieldToHuman)
        #expect(arbitrator.isAborted() == false)

        // Second Esc within 250ms (< 600ms window) triggers hard abort
        let quick = arbitrator.handleIncomingEvent(kind: .escapeKeyDown, userData: 0, timestamp: t0.addingTimeInterval(0.950), config: config)
        #expect(quick == .hardAbort)
        #expect(arbitrator.isAborted() == true)
        #expect(arbitrator.currentOwner() == .idle)
    }

    @Test("Repeated untagged mouse moves while already yielded do not spam EventBus")
    func deduplicatesHumanYieldEvents() async throws {
        let bus = EventBus()
        let store = RuntimeStateStore()
        let arbitrator = CursorArbitrator(eventBus: bus, stateStore: store)
        let config = SharedCursorConfig(enabled: true)

        let stream = bus.subscribe()
        _ = arbitrator.beginAgentControl()

        let t0 = Date()
        for i in 0..<50 {
            arbitrator.handleIncomingEvent(
                kind: .mouseMoved,
                userData: 0,
                timestamp: t0.addingTimeInterval(Double(i) * 0.008),
                config: config
            )
        }

        var yieldStatusCount = 0
        var iterator = stream.makeAsyncIterator()
        // Drain published events synchronously via a small timeout task
        let countTask = Task { () -> Int in
            var count = 0
            while let event = await iterator.next() {
                if case .hudStatusChanged(.humanYield) = event {
                    count += 1
                }
                if count >= 1 {
                    // Yield briefly to confirm no additional humanYield events queued
                    try? await Task.sleep(for: .milliseconds(30))
                    break
                }
            }
            return count
        }

        yieldStatusCount = await countTask.value
        #expect(yieldStatusCount == 1)
    }
}
