import Testing
@testable import WingsuitCore
@testable import WingsuitSensors

@Suite("DelimiterFSM")
struct DelimiterFSMTests {
    @Test("Single-chunk annotation and command blocks")
    func singleChunkAnnotationAndCommand() {
        var fsm = DelimiterFSM()

        let annEvents = fsm.process(chunk: "annotation Refactor the sidebar layout end annotation")
        #expect(annEvents == [
            .started(.annotation),
            .committed(.annotation, "Refactor the sidebar layout")
        ])
        #expect(fsm.phase == .idle)

        let cmdEvents = fsm.process(chunk: "command Click submit button end command")
        #expect(cmdEvents == [
            .started(.command),
            .committed(.command, "Click submit button")
        ])
        #expect(fsm.phase == .idle)
    }

    @Test("Halting multi-chunk speech with punctuation")
    func haltingMultiChunkSpeechAndPunctuation() {
        var fsm = DelimiterFSM()

        let e1 = fsm.process(chunk: "uh annotation,", isFinal: false)
        #expect(e1 == [.passthrough("uh"), .started(.annotation)])
        #expect(fsm.phase == .recordingAnnotation)

        let e2 = fsm.process(chunk: "change header padding", isFinal: false)
        #expect(e2 == [.partial(.annotation, "change header padding")])

        let e3 = fsm.process(chunk: "to 16 points End Annotation.", isFinal: true)
        #expect(e3 == [.committed(.annotation, "change header padding to 16 points")])
        #expect(fsm.phase == .idle)
    }

    @Test("Spoken 'stop now' hard abort clears active buffers")
    func stopNowHardAbortClearsActiveBuffers() {
        var fsm = DelimiterFSM()

        _ = fsm.process(chunk: "command move cursor to dock", isFinal: false)
        #expect(fsm.phase == .recordingCommand)

        let abortEvents = fsm.process(chunk: "wait STOP NOW!", isFinal: true)
        #expect(abortEvents == [.aborted])
        #expect(fsm.phase == .idle)

        let next = fsm.process(chunk: "annotation fresh note end annotation", isFinal: true)
        #expect(next == [
            .started(.annotation),
            .committed(.annotation, "fresh note")
        ])
    }

    @Test("Multiple sequential blocks and passthrough text")
    func multipleBlocksAndPassthrough() {
        var fsm = DelimiterFSM()
        let events = fsm.process(
            chunk: "hello world command open safari end command thanks annotation fix typo end annotation bye"
        )
        #expect(events == [
            .passthrough("hello world"),
            .started(.command),
            .committed(.command, "open safari"),
            .passthrough("thanks"),
            .started(.annotation),
            .committed(.annotation, "fix typo"),
            .passthrough("bye")
        ])
    }

    @Test("Optional explicit start command delimiters buffer long speech, execute cleanly, or abort on cancel")
    func optionalExplicitCommandDelimitersAndCancel() {
        var fsm = DelimiterFSM(requireExplicitCommandStart: true)

        // Casual 'command' word must NOT trap hybrid mode in recording
        let casual = fsm.process(chunk: "open the command palette", isFinal: true)
        #expect(casual == [.passthrough("open the command palette")])
        #expect(fsm.phase == .idle)

        // Explicit 'start command ... execute' buffers across chunks
        let s1 = fsm.process(chunk: "start command open the terminal", isFinal: false)
        #expect(s1 == [.started(.command), .partial(.command, "open the terminal")])
        #expect(fsm.phase == .recordingCommand)

        let s2 = fsm.process(chunk: "and type ls -la execute", isFinal: true)
        #expect(s2 == [.committed(.command, "open the terminal and type ls -la")])
        #expect(fsm.phase == .idle)

        // Cancel mid-command discards everything cleanly
        let aborted = fsm.process(
            chunk: "start command open the terminal and type rm -rf slash just kidding cancel",
            isFinal: true
        )
        #expect(aborted == [.started(.command), .aborted])
        #expect(fsm.phase == .idle)
    }
}
