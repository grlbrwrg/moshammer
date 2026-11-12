import MoshammerConfig
import TerminalCore
import Testing

@testable import SessionKit

/// The arrow pad (`action = "dpad"`): its key bar item, its keys through the real input path,
/// and the pad's geometry.
@Suite struct ArrowPadTests {
    private func model(_ buttons: [KeyBarButton]) -> (KeyBarModel, [ConfigIssue]) {
        var issues: [ConfigIssue] = []
        let bar = KeyBar(id: "b", name: "B", pages: [KeyBarPage(buttons: buttons)])
        return (KeyBarModel(keyBar: bar, path: "keybars.b", issues: &issues), issues)
    }

    private var padItem: KeyBarItem {
        model([KeyBarButton("Arrows", .dpad, symbol: "dpad")]).0.pages[0].items[0]
    }

    // MARK: Model

    @Test func padButtonBecomesAnItemWithFourArrowKeys() {
        let (model, issues) = model([
            KeyBarButton("Esc", .key("esc")), KeyBarButton("Arrows", .dpad, symbol: "dpad"), KeyBarButton("", .dpad, symbol: ""),
        ])
        #expect(issues.isEmpty)
        let items = model.pages[0].items
        #expect(items.map(\.isArrowPad) == [false, true, true])
        #expect(items[0].padKeys.isEmpty)

        let pad = items[1]
        #expect(pad.label == "Arrows")
        #expect(pad.symbol == "dpad")
        // The button sends nothing itself.
        #expect(pad.action == nil)
        #expect(pad.modifier == nil)
        #expect(!pad.repeats)
        #expect(pad.padKeys.map(\.label) == ["↑", "←", "↓", "→"])
        #expect(pad.padKeys.map(\.action) == [
            .key(KeyEvent(.arrowUp)), .key(KeyEvent(.arrowLeft)), .key(KeyEvent(.arrowDown)), .key(KeyEvent(.arrowRight)),
        ])
        #expect(pad.padKeys.allSatisfy { $0.repeats && !$0.isArrowPad && $0.symbol == nil && $0.modifier == nil })
        #expect(pad == KeyBarItem.arrowPad(label: "Arrows", symbol: "dpad"))

        // Without a label or symbol in a hand-built model: a glyph of its own.
        #expect(items[2].label == "✥")
        #expect(items[2].symbol == nil)
    }

    @Test func padKeysAreWhatExplicitArrowButtonsMapTo() {
        let (explicit, _) = model(Action.dpadKeys.map { KeyBarButton($0, .key($0)) })
        #expect(padItem.padKeys.map(\.action) == explicit.pages[0].items.map(\.action))
        #expect(padItem.padKeys.map(\.repeats) == explicit.pages[0].items.map(\.repeats))
        for key in ArrowPadKey.allCases {
            #expect(padItem.padKeys[key.rawValue].action == .key(KeyEvent(key.key)))
            #expect(KeyEvent.Key(named: Action.dpadKeys[key.rawValue]) == key.key)
        }
    }

    @Test func padIsNotAnActionAnywhereElse() {
        var issues: [ConfigIssue] = []
        #expect(ActionMapping.terminalAction(for: .dpad, path: "p", issues: &issues) == nil)
        #expect(issues == [ConfigIssue(.error, path: "p", ActionMapping.dpadPlacementMessage)])

        // A gesture map or a sequence that slipped past validation loses that action only.
        issues = []
        let map = GestureMap(id: "g", name: "G", actions: [.tap: .dpad, .doubleTap: .paste])
        #expect(ActionMapping.gestureActions(for: map, issues: &issues) == [.doubleTap: .paste])
        #expect(issues.map(\.path) == ["gesture_maps.tap"])

        let (model, sequenceIssues) = model([KeyBarButton("s", .sequence([.key("a"), .dpad]))])
        #expect(model.pages[0].items[0].action == .sequence([.key(KeyEvent("a"))], delay: .zero))
        #expect(!model.pages[0].items[0].isArrowPad)
        #expect(sequenceIssues.map(\.path) == ["keybars.b.pages[0].buttons[0].action[1]"])
    }

    // MARK: Input path (real libghostty-vt encoder)

    /// Performs the key bar items one after the other, as the key bar does.
    private func press(_ items: [KeyBarItem], _ controller: inout InputController, from time: Double = 0) -> [[InputEffect]] {
        items.enumerated().map { index, item in controller.perform(item.action!, at: time + Double(index)) }
    }

    private func send(_ text: String) -> InputEffect { .send(Array(text.utf8)) }

    @Test func padKeysSendWhatArrowButtonsSend() throws {
        let engine = try GhosttyTerminalEngine(cols: 80, rows: 24)
        var pad = InputController(encoder: engine)
        var bar = InputController(encoder: engine)
        let (explicit, _) = model(Action.dpadKeys.map { KeyBarButton($0, .key($0)) })
        let padKeys = padItem.padKeys
        let barKeys = explicit.pages[0].items

        // up, left, down, right
        #expect(press(padKeys, &pad) == [[send("\u{1b}[A")], [send("\u{1b}[D")], [send("\u{1b}[B")], [send("\u{1b}[C")]])
        #expect(press(barKeys, &bar) == press(padKeys, &pad))

        // Application cursor mode (vi, less): SS3 instead of CSI.
        engine.feed("\u{1b}[?1h")
        #expect(press(padKeys, &pad) == [[send("\u{1b}OA")], [send("\u{1b}OD")], [send("\u{1b}OB")], [send("\u{1b}OC")]])
        #expect(press(barKeys, &bar) == press(padKeys, &pad))
    }

    @Test func stickyModifiersApplyAndAreConsumedAsForArrowButtons() throws {
        let engine = try GhosttyTerminalEngine(cols: 80, rows: 24)
        var pad = InputController(encoder: engine)
        var bar = InputController(encoder: engine)
        let left = padItem.padKeys[ArrowPadKey.left.rawValue].action!
        let explicitLeft = model([KeyBarButton("←", .key("left"))]).0.pages[0].items[0].action!
        #expect(left == explicitLeft)

        // Alt armed (one tap): the next arrow is Alt+←, a word to the left, and Alt is used up.
        _ = pad.perform(.modifier(.alt), at: 0)
        _ = bar.perform(.modifier(.alt), at: 0)
        let first = pad.perform(left, at: 1)
        #expect(first == [send("\u{1b}[1;3D"), .modifierStateChanged(.allOff)])
        #expect(bar.perform(explicitLeft, at: 1) == first)
        // Held: the repeats that follow are plain arrows.
        #expect(pad.perform(left, at: 1.4) == [send("\u{1b}[D")])
        #expect(bar.perform(explicitLeft, at: 1.4) == [send("\u{1b}[D")])

        // Ctrl locked (double tap): every arrow is Ctrl+arrow until it is turned off.
        for time in [10.0, 10.1] {
            _ = pad.perform(.modifier(.ctrl), at: time)
            _ = bar.perform(.modifier(.ctrl), at: time)
        }
        #expect(pad.modifierState == StickyModifierState(ctrl: .locked))
        for (padKey, barKey) in zip(padItem.padKeys, Action.dpadKeys) {
            let viaPad = pad.perform(padKey.action!, at: 11)
            let viaBar = bar.perform(.key(KeyEvent(named: barKey)!), at: 11)
            #expect(viaPad == viaBar)
            #expect(viaPad.count == 1)
        }
        #expect(pad.perform(left, at: 12) == [send("\u{1b}[1;5D")])
        #expect(pad.modifierState == bar.modifierState)
    }

    // MARK: Accessibility

    @Test func spokenNames() {
        let button = KeyBarAccessibility.describe(padItem)
        #expect(button.label == "Arrow keys")
        #expect(button.hint == "Shows or hides the arrow keys")
        #expect(KeyBarAccessibility.arrowPadValue(shown: true) == "shown")
        #expect(KeyBarAccessibility.arrowPadValue(shown: false) == "hidden")
        #expect(padItem.padKeys.map { KeyBarAccessibility.describe($0).label } == [
            "Up arrow", "Left arrow", "Down arrow", "Right arrow",
        ])
    }

    // MARK: Geometry

    private let rules = ArrowPadLayout()

    @Test func invertedTLayout() {
        let pad = rules.layout(.invertedT)
        #expect(pad.arrangement == .invertedT)
        // 3 × 48 + 2 × 4 + 2 × 5 wide, 2 × 44 + 4 + 2 × 5 high.
        #expect(pad.width == 162)
        #expect(pad.height == 102)
        #expect(pad.frame(of: .up) == PadRect(x: 57, y: 5, width: 48, height: 44))
        #expect(pad.frame(of: .left) == PadRect(x: 5, y: 53, width: 48, height: 44))
        #expect(pad.frame(of: .down) == PadRect(x: 57, y: 53, width: 48, height: 44))
        #expect(pad.frame(of: .right) == PadRect(x: 109, y: 53, width: 48, height: 44))
        checkKeys(pad)
        // The backing: ↑'s cell and the bottom row; the corners beside ↑ are not part of the pad.
        #expect(pad.panels == [
            PadRect(x: 52, y: 0, width: 58, height: 54), PadRect(x: 0, y: 48, width: 162, height: 54),
        ])
        #expect(pad.contains(x: 81, y: 20))
        #expect(pad.contains(x: 10, y: 80))
        #expect(pad.contains(x: 55, y: 51))  // the gap between two keys does not leak a tap
        #expect(!pad.contains(x: 10, y: 20))
        #expect(!pad.contains(x: 150, y: 20))
        #expect(!pad.contains(x: 81, y: -1))
        #expect(!pad.contains(x: 81, y: 102))
    }

    @Test func rowLayoutWhereHeightIsScarce() {
        #expect(rules.requiredHeight(.invertedT) == 108)
        #expect(rules.requiredHeight(.row) == 60)
        #expect(rules.arrangement(availableHeight: 600) == .invertedT)
        #expect(rules.arrangement(availableHeight: 108) == .invertedT)
        #expect(rules.arrangement(availableHeight: 107) == .row)
        #expect(rules.arrangement(availableHeight: 0) == .row)

        let pad = rules.layout(.row)
        #expect(pad.width == 214)
        #expect(pad.height == 54)
        // ← ↑ ↓ →, as on a bar.
        let order: [ArrowPadKey] = [.left, .up, .down, .right]
        #expect(order.map { pad.frame(of: $0).x } == [5, 57, 109, 161])
        #expect(pad.panels == [PadRect(x: 0, y: 0, width: 214, height: 54)])
        checkKeys(pad)
    }

    /// Every key is a 44 pt touch target, inside the pad, and no two overlap.
    private func checkKeys(_ pad: ArrowPadLayout.Result) {
        #expect(pad.keys.count == ArrowPadKey.allCases.count)
        for (index, key) in pad.keys.enumerated() {
            #expect(key.width >= 44 && key.height >= 44)
            #expect(key.x >= 0 && key.y >= 0 && key.maxX <= pad.width && key.maxY <= pad.height)
            #expect(pad.contains(x: key.midX, y: key.midY))
            for other in pad.keys[(index + 1)...] {
                let apart = key.maxX <= other.x || other.maxX <= key.x || key.maxY <= other.y || other.maxY <= key.y
                #expect(apart)
            }
        }
    }

    @Test func padIsCentredOverItsButtonAndClampedToTheScreen() {
        // A 393 pt portrait phone, no side insets; 4 pt margin.
        func x(_ anchor: Double, min: Double = 0, max: Double = 393) -> Double {
            rules.originX(anchorMidX: anchor, padWidth: 162, minX: min, maxX: max)
        }
        #expect(x(200) == 119)
        #expect(x(200.4) == 119)
        // A button near the left or right end: the pad stops at the margin.
        #expect(x(20) == 4)
        #expect(x(-50) == 4)
        #expect(x(380) == 227)
        #expect(x(1000) == 227)
        #expect(x(85) == 4)
        #expect(x(86) == 5)
        // Landscape with a notch: the side insets are kept free.
        #expect(x(60, min: 59, max: 793) == 63)
        #expect(x(790, min: 59, max: 793) == 627)
        // Narrower than the pad: centred, never an inverted range.
        #expect(x(10, min: 0, max: 150) == -6)
    }

    @Test func slideHitTesting() {
        let pad = rules.layout(.invertedT)
        func key(_ x: Double, _ y: Double) -> ArrowPadKey? { rules.key(atX: x, y: y, in: pad) }
        #expect(key(81, 27) == .up)
        #expect(key(29, 75) == .left)
        #expect(key(81, 75) == .down)
        #expect(key(133, 75) == .right)
        // Coming up from the button, just below the pad: already on the bottom row.
        #expect(key(81, 104) == .down)
        #expect(key(81, 106) == nil)
        // In the gap between two keys: the nearer one.
        #expect(key(54, 75) == .left)
        #expect(key(56, 75) == .down)
        #expect(key(81, 50) == .up)
        #expect(key(81, 52) == .down)
        // The free corners and far away: nothing.
        #expect(key(20, 20) == nil)
        #expect(key(140, 10) == nil)
        #expect(key(-20, 75) == nil)
        #expect(key(81, 300) == nil)

        let row = rules.layout(.row)
        #expect(rules.key(atX: 20, y: 30, in: row) == .left)
        #expect(rules.key(atX: 190, y: 30, in: row) == .right)
    }

    @Test func slideStartsOnlyOnAMostlyUpwardDrag() {
        #expect(ArrowPadLayout.isSlideUp(dx: 0, dy: -12))
        #expect(ArrowPadLayout.isSlideUp(dx: 10, dy: -20))
        #expect(ArrowPadLayout.isSlideUp(dx: -30, dy: -40))
        // Not far enough yet, sideways (the bar scrolls), diagonal towards sideways, or down.
        #expect(!ArrowPadLayout.isSlideUp(dx: 0, dy: -11))
        #expect(!ArrowPadLayout.isSlideUp(dx: 40, dy: 0))
        #expect(!ArrowPadLayout.isSlideUp(dx: 40, dy: -30))
        #expect(!ArrowPadLayout.isSlideUp(dx: -20, dy: -20))
        #expect(!ArrowPadLayout.isSlideUp(dx: 0, dy: 30))
    }

    @Test func padRect() {
        let rect = PadRect(x: 10, y: 20, width: 30, height: 40)
        #expect(rect.maxX == 40 && rect.maxY == 60 && rect.midX == 25 && rect.midY == 40)
        #expect(rect.contains(x: 10, y: 20))
        #expect(!rect.contains(x: 40, y: 20))
        #expect(rect.expanded(by: 5) == PadRect(x: 5, y: 15, width: 40, height: 50))
        #expect(rect.union(PadRect(x: 0, y: 30, width: 20, height: 50)) == PadRect(x: 0, y: 20, width: 40, height: 60))
    }
}
