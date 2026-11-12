import MoshammerConfig
import TerminalCore
import Testing

@testable import SessionKit

@Suite struct ActionMappingTests {
    private func map(_ action: Action, zellij: [String: Action] = Presets.zellijActions) -> (TerminalAction?, [ConfigIssue]) {
        var issues: [ConfigIssue] = []
        let result = ActionMapping.terminalAction(for: action, zellijActions: zellij, path: "p", issues: &issues)
        return (result, issues)
    }

    @Test func keysWithModifiers() {
        #expect(map(.key("esc")).0 == .key(KeyEvent(.escape)))
        #expect(map(.key("c", ctrl: true)).0 == .key(KeyEvent("c", modifiers: .control)))
        #expect(map(.key("up", alt: true, shift: true)).0 == .key(KeyEvent(.arrowUp, modifiers: [.alt, .shift])))
        #expect(map(.key("page_down")).0 == .key(KeyEvent(.pageDown)))
        #expect(map(.key("space")).0 == .key(KeyEvent(" ")))
        #expect(map(.key("f5")).0 == .key(KeyEvent(.function(5))))
        #expect(map(.key("ä")).0 == .key(KeyEvent("ä")))
    }

    @Test func everyNamedConfigKeyMaps() {
        for name in KeyChord.namedKeys {
            let (action, issues) = map(.key(name))
            #expect(action != nil, "\(name)")
            #expect(issues.isEmpty, "\(name)")
        }
    }

    @Test func unknownKeyIsAnIssueNotACrash() {
        let (action, issues) = map(.key("escape"))
        #expect(action == nil)
        #expect(issues.count == 1)
        #expect(issues[0].path == "p")
        #expect(issues[0].severity == .error)
        #expect(issues[0].message.contains("unknown key \"escape\""))
        #expect(issues[0].message.contains("esc, tab"))
        #expect(map(.key("")).0 == nil)
    }

    @Test func textSequenceAndUnits() {
        #expect(map(.text("/clear", enter: true)).0 == .text("/clear", enter: true))
        #expect(map(.text("", enter: true)).0 == .text("", enter: true))
        #expect(map(.text("")).0 == nil)
        #expect(map(.sequence([.text("y"), .key("enter")], delayMs: 50)).0
            == .sequence([.text("y", enter: false), .key(KeyEvent(.enter))], delay: .milliseconds(50)))
        #expect(map(.sequence([.key("a")], delayMs: 99_999)).0 == .sequence([.key(KeyEvent("a"))], delay: .milliseconds(5000)))
        #expect(map(.modifier(.ctrl)).0 == .modifier(.ctrl))
        #expect(map(.modifier(.alt)).0 == .modifier(.alt))
        #expect(map(.paste).0 == .paste)
        #expect(map(.voice).0 == .voice)
        #expect(map(.voiceLanguageToggle).0 == .voiceLanguageToggle)
        #expect(map(.openSessionPicker).0 == .openSessionPicker)
        #expect(map(.switchSession(.next)).0 == .switchSession(.next))
        #expect(map(.switchSession(.previous)).0 == .switchSession(.previous))
        #expect(map(.switchSession(.index(2))).0 == .switchSession(.index(2)))
        #expect(map(.switchSession(.index(0))).0 == nil)
    }

    @Test func sequenceKeepsItsGoodSteps() {
        let (action, issues) = map(.sequence([.key("a"), .key("nope"), .key("b")]))
        #expect(action == .sequence([.key(KeyEvent("a")), .key(KeyEvent("b"))], delay: .zero))
        #expect(issues.map(\.path) == ["p[1]"])
        let (empty, emptyIssues) = map(.sequence([]))
        #expect(empty == nil)
        #expect(emptyIssues.count == 1)
        #expect(map(.sequence([.key("nope")])).0 == nil)
    }

    @Test func zellijActionsResolveToKeys() {
        let control = KeyEvent("t", modifiers: .control)
        #expect(map(.zellij("tab_next")).0 == .sequence([.key(control), .key(KeyEvent("l")), .key(control)], delay: .zero))
        #expect(map(.zellij("scroll_mode")).0 == .key(KeyEvent("s", modifiers: .control)))
        // Also inside a sequence.
        #expect(map(.sequence([.zellij("scroll_mode"), .key("page_up")])).0
            == .sequence([.key(KeyEvent("s", modifiers: .control)), .key(KeyEvent(.pageUp))], delay: .zero))
    }

    @Test func unknownAndCyclicZellijActions() {
        let (action, issues) = map(.zellij("tab_nxt"))
        #expect(action == nil)
        #expect(issues.first?.message.contains("unknown Zellij action \"tab_nxt\"") == true)
        #expect(issues.first?.message.contains("tab_next") == true)

        let (cyclic, cyclicIssues) = map(.zellij("a"), zellij: ["a": .zellij("b"), "b": .zellij("a")])
        #expect(cyclic == nil)
        #expect(cyclicIssues.count == 1)
        #expect(cyclicIssues[0].message.contains("refers to itself"))
    }

    @Test func gestureMapOfThePreset() {
        var issues: [ConfigIssue] = []
        let actions = ActionMapping.gestureActions(
            for: Presets.defaultGestureMap, zellijActions: Presets.zellijActions, issues: &issues)
        #expect(issues.isEmpty)
        #expect(Set(actions.keys) == [.swipeLeft, .swipeRight, .twoFingerSwipeLeft, .twoFingerSwipeRight])
        #expect(actions[.twoFingerSwipeLeft] == .switchSession(.next))
        #expect(actions[.twoFingerSwipeRight] == .switchSession(.previous))
        let control = KeyEvent("t", modifiers: .control)
        #expect(actions[.swipeRight] == .sequence([.key(control), .key(KeyEvent("h")), .key(control)], delay: .zero))
        #expect(actions[.tap] == nil)
    }

    @Test func gestureMapCoversEveryGestureAndDropsBadOnes() {
        var all: [Gesture: Action] = [:]
        for gesture in Gesture.allCases { all[gesture] = .paste }
        all[.longPress] = .key("bogus")
        var issues: [ConfigIssue] = []
        let actions = ActionMapping.gestureActions(
            for: GestureMap(id: "g", name: "G", actions: all), path: "gesture_maps.g", issues: &issues)
        #expect(actions.count == Gesture.allCases.count - 1)
        #expect(actions[.longPress] == nil)
        #expect(actions[.doubleTap] == .paste)
        #expect(issues.map(\.path) == ["gesture_maps.g.long_press"])
        // The two enums stay in step.
        #expect(Set(Gesture.allCases.map(\.rawValue)) == Set(TerminalGesture.allCases.map(\.rawValue)))
    }

    @Test func scrollModes() {
        var issues: [ConfigIssue] = []
        let wheel = ActionMapping.scrollConfiguration(
            for: ScrollSettings(mode: .wheel, pixelsPerStep: 30, acceleration: 1.5), issues: &issues)
        #expect(wheel == ScrollConfiguration(mode: .wheel, pointsPerStep: 30, acceleration: 1.5))
        let scrollback = ActionMapping.scrollConfiguration(for: ScrollSettings(mode: .scrollback), issues: &issues)
        #expect(scrollback.mode == .scrollback)
        #expect(issues.isEmpty)
    }

    @Test func scrollPresetsMap() {
        for preset in Presets.scrollPresets {
            var issues: [ConfigIssue] = []
            let configuration = ActionMapping.scrollConfiguration(for: preset.settings, issues: &issues)
            #expect(issues.isEmpty, "\(preset.id)")
            switch preset.settings.mode {
            case .wheel: #expect(configuration.mode == .wheel)
            case .scrollback: #expect(configuration.mode == .scrollback)
            case .keys:
                guard case .keys = configuration.mode else {
                    Issue.record("\(preset.id) did not map to keys")
                    continue
                }
            }
        }
        var issues: [ConfigIssue] = []
        let pages = ActionMapping.scrollConfiguration(
            for: Presets.scrollPresets.first { $0.id == "pages" }!.settings, issues: &issues)
        #expect(pages.mode == .keys(up: .key(KeyEvent(.pageUp)), down: .key(KeyEvent(.pageDown))))
        #expect(pages.pointsPerStep == 80)
        let alt = ActionMapping.scrollConfiguration(
            for: Presets.scrollPresets.first { $0.id == "alt-arrows" }!.settings, issues: &issues)
        #expect(alt.mode == .keys(up: .key(KeyEvent(.arrowUp, modifiers: .alt)), down: .key(KeyEvent(.arrowDown, modifiers: .alt))))
    }

    @Test func keysModeDrivesTheInputController() {
        var issues: [ConfigIssue] = []
        let configuration = ActionMapping.scrollConfiguration(
            for: ScrollSettings(mode: .keys, pixelsPerStep: 10, up: .key("page_up"), down: .zellij("scroll_page_down")),
            zellijActions: Presets.zellijActions, issues: &issues)
        var controller = InputController(encoder: RecordingEncoder(), scroll: configuration)
        controller.scrollBegan(at: 0)
        // Finger down by two steps = scroll up twice.
        let up = controller.scrollChanged(deltaY: 20, at: 0.1, cellHeight: 16, column: 0, row: 0)
        #expect(up == [.send(Array("<pageUp><pageUp>".utf8))])
        let down = controller.scrollChanged(deltaY: -10, at: 0.2, cellHeight: 16, column: 0, row: 0)
        #expect(down == [.send(Array("<pageDown>".utf8))])
    }

    @Test func brokenKeysModeFallsBackToWheel() {
        var issues: [ConfigIssue] = []
        let missing = ActionMapping.scrollConfiguration(
            for: ScrollSettings(mode: .keys, up: .key("up")), path: "profiles.a.scroll", issues: &issues)
        #expect(missing.mode == .wheel)
        #expect(issues.map(\.path) == ["profiles.a.scroll.down", "profiles.a.scroll.mode"])
        #expect(issues.last?.severity == .warning)

        issues = []
        let bad = ActionMapping.scrollConfiguration(
            for: ScrollSettings(mode: .keys, up: .key("upp"), down: .key("down")), path: "s", issues: &issues)
        #expect(bad.mode == .wheel)
        #expect(issues.map(\.path) == ["s.up", "s.mode"])
    }

    @Test func badScrollNumbersUseDefaults() {
        var issues: [ConfigIssue] = []
        let configuration = ActionMapping.scrollConfiguration(
            for: ScrollSettings(mode: .wheel, pixelsPerStep: 0, acceleration: -1), path: "s", issues: &issues)
        #expect(configuration.pointsPerStep == 20)
        #expect(configuration.acceleration == 1)
        #expect(issues.map(\.path) == ["s.pixels_per_step", "s.acceleration"])
    }

    @Test func sessionInputPlanForADefaultProfile() {
        let profile = Profile(id: "devbox", name: "Dev", host: "h", user: "u")
        let plan = SessionInputPlan(
            profile: profile, keyBar: Presets.claudeZellijKeyBar, gestureMap: Presets.defaultGestureMap,
            zellijActions: Presets.zellijActions)
        #expect(plan.issues.isEmpty)
        #expect(plan.issueSummary == nil)
        #expect(plan.keyBar.pages.count == 2)
        #expect(plan.gestures.count == 4)
        #expect(plan.scroll.mode == .wheel)
        #expect(plan.keyScrollMode == nil)
        #expect(plan.confirmMultilinePaste)
    }

    @Test func sessionInputPlanReportsWhatItIgnored() {
        var profile = Profile(id: "pi", name: "Pi", host: "h", user: "u", pasteConfirmMultiline: false)
        profile.scroll = ScrollSettings(mode: .scrollback, up: .key("page_up"), down: .key("page_down"))
        let bar = KeyBar(id: "b", name: "B", pages: [
            KeyBarPage(buttons: [KeyBarButton("ok", .key("a")), KeyBarButton("bad", .key("nope")), KeyBarButton("z", .zellij("gone"))]),
        ])
        let plan = SessionInputPlan(profile: profile, keyBar: bar, gestureMap: Presets.defaultGestureMap, zellijActions: [:])
        #expect(plan.keyBar.pages[0].items.map(\.label) == ["ok"])
        #expect(plan.gestures.keys.sorted { $0.rawValue < $1.rawValue } == [.twoFingerSwipeLeft, .twoFingerSwipeRight])
        #expect(plan.scroll.mode == .scrollback)
        // The profile's scroll keys stay available for the scroll picker.
        #expect(plan.keyScrollMode == .keys(up: .key(KeyEvent(.pageUp)), down: .key(KeyEvent(.pageDown))))
        #expect(!plan.confirmMultilinePaste)
        #expect(plan.issues.count == 4)
        #expect(plan.issues[0].path == "keybars.b.pages[0].buttons[1].action")
        #expect(plan.issueSummary?.hasPrefix("Config: keybars.b.pages[0].buttons[1].action unknown key") == true)
        #expect(plan.issueSummary?.hasSuffix("(and 3 more)") == true)
    }
}

/// `<key>` per key press, `{button}` per mouse event, `[paste:…]` (or bracketed) per paste.
final class RecordingEncoder: TerminalInputEncoder, @unchecked Sendable {
    var mouseEnabled = true
    var bracketedPaste = false

    func encodeKey(_ event: KeyEvent) -> [UInt8]? {
        switch event.key {
        case .character(let c): Array("<\(c)>".utf8)
        default: Array("<\(event.key)>".utf8)
        }
    }

    func encodeMouse(_ event: MouseEvent) -> [UInt8]? {
        mouseEnabled ? Array("{\(event.button.map { "\($0)" } ?? "none")}".utf8) : nil
    }

    func encodePaste(_ text: String) -> [UInt8] {
        Array((bracketedPaste ? "[200~\(text)[201~" : text).utf8)
    }
}
