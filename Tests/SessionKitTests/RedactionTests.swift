import MoshammerConfig
import TerminalCore
import Testing

@testable import SessionKit

/// PLAN M10, logging audit: values that carry terminal content (dictation transcripts,
/// clipboard payloads) never show it in a description, a debug description or a `dump`,
/// so a log statement added later cannot leak it.
@Suite struct RedactionTests {
    private static let secret = "hunter2-TOP-SECRET-content"

    private func renderings<T>(_ value: T) -> [String] {
        var dumped = ""
        dump(value, to: &dumped)
        return ["\(value)", String(describing: value), String(reflecting: value), dumped, "\([value])", "\(Optional(value) as Any)"]
    }

    private func expectRedacted<T>(_ value: T, sourceLocation: SourceLocation = #_sourceLocation) {
        for text in renderings(value) {
            #expect(!text.contains(Self.secret), "leaked in: \(text.prefix(120))", sourceLocation: sourceLocation)
            #expect(!text.contains("hunter2"), sourceLocation: sourceLocation)
        }
    }

    @Test func clipboardPayloads() {
        let write = TerminalClipboardWrite(target: .clipboard, payload: Array(Self.secret.utf8))
        expectRedacted(write)
        expectRedacted(TerminalEvent.clipboardWrite(write))
        #expect("\(write)".contains("\(Self.secret.utf8.count) bytes"))
        #expect("\(TerminalClipboardWrite(target: .clipboard, payload: nil))".contains("clear"))

        var gate = ClipboardGate(policy: .ask, host: "devbox")
        let outcome = gate.receive(write, presentable: true, now: .now)
        expectRedacted(outcome)
        expectRedacted(gate)
        let resolution = gate.answer(.allowOnce)
        #expect(resolution.text == Self.secret)
        expectRedacted(resolution)

        var allowing = ClipboardGate(policy: .allow, host: "devbox")
        let written = allowing.receive(write, presentable: true, now: .now)
        #expect(written == .write(Self.secret))
        expectRedacted(written)
        // The toast and the prompt name sizes and the host, never the text.
        #expect(!ClipboardGate.copiedToast(characterCount: Self.secret.count).contains("hunter2"))
    }

    @Test func dictationTranscripts() {
        var transcript = VoiceTranscript()
        transcript.apply(Self.secret, isFinal: true)
        transcript.apply("more \(Self.secret)", isFinal: false)
        expectRedacted(transcript)
        expectRedacted(VoiceSendPlan(text: Self.secret, enter: true))
        expectRedacted(VoicePhase.review(Self.secret))
        #expect("\(VoicePhase.review(Self.secret))" == "review(<redacted, \(Self.secret.count) characters>)")
        #expect("\(VoicePhase.listening)" == "listening")

        var machine = VoiceMachine()
        _ = machine.handle(.micPressed(language: .en, mode: .review))
        expectRedacted(machine.phase)
    }

    @Test func pasteConfirmationNamesSizesOnly() {
        let confirmation = PasteConfirmation(concerns: [.multiline], lineCount: 2, characterCount: Self.secret.count)
        #expect(!confirmation.message.contains("hunter2"))
        #expect(!confirmation.title.contains("hunter2"))
    }
}
