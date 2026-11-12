import MoshammerConfig
import TerminalCore
import Testing

@testable import SessionKit

@Suite struct ClipboardGateTests {
    private let t0 = ContinuousClock.now

    private func write(_ text: String) -> TerminalClipboardWrite {
        TerminalClipboardWrite(target: .clipboard, payload: Array(text.utf8))
    }

    private func gate(_ policy: ClipboardPolicy) -> ClipboardGate {
        ClipboardGate(policy: policy, host: "dev.example.com")
    }

    // MARK: allow

    @Test func allowWritesAtOnce() {
        var gate = gate(.allow)
        #expect(gate.receive(write("hello"), presentable: true, now: t0) == .write("hello"))
        #expect(gate.prompt == nil)
        #expect(!gate.hasHeldRequest)
    }

    @Test func allowAlsoWritesFromASessionThatIsNotOnScreen() {
        var gate = gate(.allow)
        #expect(gate.receive(write("from the background"), presentable: false, now: t0) == .write("from the background"))
    }

    @Test func textIsNotAltered() {
        var gate = gate(.allow)
        let text = "  line one\r\nline two\n\ttabbed \u{1b}[31mred\u{1b}[0m ünïcödé 😀  \n"
        #expect(gate.receive(write(text), presentable: true, now: t0) == .write(text))
        #expect(gate.receive(TerminalClipboardWrite(target: .primary, payload: Array("p".utf8)), presentable: true, now: t0) == .write("p"))
        #expect(gate.receive(TerminalClipboardWrite(target: .selection, payload: Array("s".utf8)), presentable: true, now: t0) == .write("s"))
    }

    // MARK: deny

    @Test func denyIgnoresAndReportsOnce() {
        var gate = gate(.deny)
        #expect(gate.receive(write("a"), presentable: true, now: t0) == .rejected(.denied(firstTime: true)))
        #expect(gate.receive(write("b"), presentable: true, now: t0) == .rejected(.denied(firstTime: false)))
        #expect(gate.prompt == nil)
        #expect(ClipboardGate.toast(for: .denied(firstTime: true)) != nil)
        #expect(ClipboardGate.toast(for: .denied(firstTime: false)) == nil)
    }

    // MARK: Limits

    @Test func refusesClearRequestsEmptyOversizedAndNonText() {
        for policy in [ClipboardPolicy.allow, .ask] {
            var gate = gate(policy)
            #expect(
                gate.receive(TerminalClipboardWrite(target: .clipboard, payload: nil), presentable: true, now: t0)
                    == .rejected(.clearRequest))
            #expect(
                gate.receive(TerminalClipboardWrite(target: .clipboard, payload: []), presentable: true, now: t0)
                    == .rejected(.clearRequest))
            #expect(gate.receive(write("a\u{0}b"), presentable: true, now: t0) == .rejected(.containsNUL))
            #expect(
                gate.receive(
                    TerminalClipboardWrite(target: .clipboard, payload: [0xFF, 0xFE, 0x41]), presentable: true, now: t0)
                    == .rejected(.notText))
            // A truncated UTF-8 sequence is not text either.
            #expect(
                gate.receive(
                    TerminalClipboardWrite(target: .clipboard, payload: [0x41, 0xF0, 0x9F]), presentable: true, now: t0)
                    == .rejected(.notText))
            #expect(gate.prompt == nil)
            #expect(!gate.hasHeldRequest)
        }
    }

    @Test func sizeLimitIsOneMebibyteDecoded() {
        var gate = gate(.allow)
        let limit = [UInt8](repeating: 0x61, count: 1 << 20)
        guard case .write(let text) = gate.receive(
            TerminalClipboardWrite(target: .clipboard, payload: limit), presentable: true, now: t0)
        else {
            Issue.record("1 MiB must be accepted")
            return
        }
        #expect(text.utf8.count == 1 << 20)
        #expect(
            gate.receive(
                TerminalClipboardWrite(target: .clipboard, payload: limit + [0x61]), presentable: true, now: t0)
                == .rejected(.tooLarge(bytes: (1 << 20) + 1)))

        var small = ClipboardGate(policy: .allow, host: "h", maxBytes: 4)
        #expect(small.receive(write("12345"), presentable: true, now: t0) == .rejected(.tooLarge(bytes: 5)))
        #expect(small.receive(write("1234"), presentable: true, now: t0) == .write("1234"))
    }

    // MARK: ask

    @Test func askPromptsWithSizesOnly() {
        var gate = gate(.ask)
        guard case .prompt(let prompt) = gate.receive(write("secret token"), presentable: true, now: t0) else {
            Issue.record("no prompt")
            return
        }
        #expect(prompt.host == "dev.example.com")
        #expect(prompt.characterCount == 12)
        #expect(prompt.message == "dev.example.com wants to copy 12 characters to the clipboard.")
        #expect(!prompt.message.contains("secret"))
        #expect(gate.prompt == prompt)
    }

    @Test func allowOnceWritesAndKeepsAsking() {
        var gate = gate(.ask)
        _ = gate.receive(write("one"), presentable: true, now: t0)
        #expect(gate.answer(.allowOnce) == .init(text: "one", persistAllow: false))
        #expect(gate.prompt == nil)
        #expect(gate.policy == .ask)
        guard case .prompt = gate.receive(write("two"), presentable: true, now: t0) else {
            Issue.record("must ask again")
            return
        }
    }

    @Test func alwaysWritesAndSwitchesToAllow() {
        var gate = gate(.ask)
        _ = gate.receive(write("one"), presentable: true, now: t0)
        #expect(gate.answer(.allowAlways) == .init(text: "one", persistAllow: true))
        #expect(gate.policy == .allow)
        #expect(gate.receive(write("two"), presentable: true, now: t0) == .write("two"))
    }

    @Test func denyDropsTheRequest() {
        var gate = gate(.ask)
        _ = gate.receive(write("one"), presentable: true, now: t0)
        #expect(gate.answer(.deny) == .init(text: nil, persistAllow: false))
        #expect(gate.prompt == nil)
        #expect(!gate.hasHeldRequest)
        // An answer without a prompt does nothing.
        #expect(gate.answer(.allowOnce) == .init(text: nil, persistAllow: false))
    }

    @Test func rapidRequestsDoNotStackTheLatestWins() {
        var gate = gate(.ask)
        var ids: Set<Int> = []
        for index in 1...50 {
            guard case .prompt(let prompt) = gate.receive(
                write(String(repeating: "x", count: index)), presentable: true, now: t0 + .milliseconds(index))
            else {
                Issue.record("no prompt")
                return
            }
            ids.insert(prompt.id)
            #expect(prompt.characterCount == index)
        }
        #expect(ids.count == 50, "the prompt is updated, not duplicated")
        #expect(gate.prompt?.characterCount == 50)
        // One answer settles it; nothing else is queued behind.
        #expect(gate.answer(.allowOnce).text == String(repeating: "x", count: 50))
        #expect(gate.prompt == nil)
        #expect(gate.answer(.allowOnce).text == nil)
    }

    @Test func aRejectedRequestDoesNotReplaceTheWaitingOne() {
        var gate = gate(.ask)
        _ = gate.receive(write("good"), presentable: true, now: t0)
        #expect(gate.receive(write("bad\u{0}"), presentable: true, now: t0) == .rejected(.containsNUL))
        #expect(gate.answer(.allowOnce).text == "good")
    }

    // MARK: Background sessions and the lock

    @Test func aRequestFromAHiddenSessionIsHeldUntilItIsShown() {
        var gate = gate(.ask)
        #expect(gate.receive(write("first"), presentable: false, now: t0) == .held)
        #expect(gate.receive(write("second"), presentable: false, now: t0 + .seconds(1)) == .held)
        #expect(gate.prompt == nil, "no prompt while hidden (another session, home, or the lock cover)")
        #expect(gate.hasHeldRequest)
        #expect(gate.answer(.allowOnce).text == nil, "nothing to answer yet")

        let prompt = gate.becamePresentable(now: t0 + .seconds(30))
        #expect(prompt?.characterCount == 6, "the latest request")
        #expect(!gate.hasHeldRequest)
        #expect(gate.answer(.allowOnce).text == "second")
        #expect(gate.becamePresentable(now: t0 + .seconds(31)) == nil)
    }

    @Test func aStaleHeldRequestIsDropped() {
        var gate = gate(.ask)
        _ = gate.receive(write("old"), presentable: false, now: t0)
        #expect(gate.becamePresentable(now: t0 + .seconds(601)) == nil)
        #expect(!gate.hasHeldRequest)
        #expect(gate.prompt == nil)
    }

    @Test func anOpenPromptSurvivesHidingAndComesBack() {
        var gate = gate(.ask)
        _ = gate.receive(write("text"), presentable: true, now: t0)
        gate.becameHidden()  // the app locked, or the user switched away
        #expect(gate.prompt == nil)
        #expect(gate.hasHeldRequest)
        #expect(gate.answer(.allowOnce).text == nil)
        #expect(gate.becamePresentable(now: t0 + .seconds(5))?.characterCount == 4)
        #expect(gate.answer(.allowOnce).text == "text")
    }

    @Test func aPolicyChangeResolvesTheWaitingRequest() {
        var held = gate(.ask)
        _ = held.receive(write("text"), presentable: false, now: t0)
        #expect(held.setPolicy(.allow) == .init(text: "text", persistAllow: false))
        #expect(!held.hasHeldRequest)

        var prompting = gate(.ask)
        _ = prompting.receive(write("text"), presentable: true, now: t0)
        #expect(prompting.setPolicy(.deny) == .init(text: nil, persistAllow: false))
        #expect(prompting.prompt == nil)

        var same = gate(.ask)
        _ = same.receive(write("text"), presentable: true, now: t0)
        #expect(same.setPolicy(.ask).text == nil)
        #expect(same.prompt != nil)
    }

    // MARK: Texts

    @Test func toastsShowCountsOnly() {
        #expect(ClipboardGate.copiedToast(characterCount: 1) == "Copied 1 character")
        #expect(ClipboardGate.copiedToast(characterCount: 16) == "Copied 16 characters")
        #expect(ClipboardGate.toast(for: .clearRequest) == nil)
        #expect(ClipboardGate.toast(for: .tooLarge(bytes: 5)) != nil)
    }

    @Test func charactersAreCountedAsTheUserSeesThem() {
        var gate = gate(.ask)
        guard case .prompt(let prompt) = gate.receive(write("a😀é"), presentable: true, now: t0) else { return }
        #expect(prompt.characterCount == 3)
    }
}
