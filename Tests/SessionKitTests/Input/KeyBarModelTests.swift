import MoshammerConfig
import TerminalCore
import Testing

@testable import SessionKit

@Suite struct KeyBarModelTests {
    private func presetModel() -> KeyBarModel {
        var issues: [ConfigIssue] = []
        let model = KeyBarModel(keyBar: Presets.claudeZellijKeyBar, zellijActions: Presets.zellijActions, issues: &issues)
        #expect(issues.isEmpty)
        return model
    }

    @Test func claudeZellijPresetRendersSensibly() {
        let model = presetModel()
        #expect(model.pages.map(\.name) == ["Main", "Zellij"])
        let main = model.pages[0].items
        // PLAN M3: Esc, Tab, Ctrl, Alt, `:`, `/`, arrows (one arrow pad button), `/clear⏎`,
        // Zellij prev/next tab, paste, mic.
        #expect(main.map(\.label) == [
            "Esc", "Tab", "Ctrl", "Alt", ":", "/", "Arrows", "/clear⏎", "◀ Tab", "Tab ▶", "Paste", "Mic",
        ])
        #expect(main.map(\.symbol) == [
            nil, nil, nil, nil, nil, nil, "dpad", nil, nil, nil, "doc.on.clipboard", "mic",
        ])
        #expect(main.filter(\.isArrowPad).map(\.label) == ["Arrows"])
        #expect(main[0].action == .key(KeyEvent(.escape)))
        #expect(main[2].modifier == .ctrl)
        #expect(main[3].modifier == .alt)
        #expect(main.filter { $0.modifier != nil }.count == 2)
        // Nothing on the bar itself repeats; the arrows on the pad do.
        #expect(main.filter(\.repeats).isEmpty)
        #expect(main[6].padKeys.map(\.label) == ["↑", "←", "↓", "→"])
        #expect(main[6].padKeys.allSatisfy { $0.repeats })
        #expect(main[7].action == .text("/clear", enter: true))
        let control = KeyEvent("t", modifiers: .control)
        #expect(main[8].action == .sequence([.key(control), .key(KeyEvent("h")), .key(control)], delay: .zero))
        #expect(main[10].action == .paste)
        #expect(main[11].action == .voice)
        // Labels are short enough for a thumb-sized button.
        #expect(main.allSatisfy { $0.label.count <= 7 })

        let more = model.pages[1].items
        #expect(more.map(\.label) == ["Scroll", "PgUp", "PgDn", "New tab", "Sessions", "^C", "DE/EN"])
        #expect(more.filter(\.repeats).map(\.label) == ["PgUp", "PgDn"])
    }

    @Test func repeatRule() {
        #expect(KeyBarItem.repeats(.key(KeyEvent(.backspace))))
        #expect(KeyBarItem.repeats(.key(KeyEvent(.delete))))
        #expect(KeyBarItem.repeats(.key(KeyEvent(.arrowLeft, modifiers: .alt))))
        #expect(!KeyBarItem.repeats(.key(KeyEvent(.escape))))
        #expect(!KeyBarItem.repeats(.key(KeyEvent(.tab))))
        #expect(!KeyBarItem.repeats(.key(KeyEvent("x"))))
        #expect(!KeyBarItem.repeats(.text("x", enter: false)))
        #expect(!KeyBarItem.repeats(.sequence([.key(KeyEvent(.arrowUp))])))
        #expect(!KeyBarItem.repeats(.modifier(.ctrl)))
        #expect(!KeyBarItem.repeats(.paste))
    }

    @Test func unusableButtonsAndEmptyPagesAreDropped() {
        let bar = KeyBar(id: "b", name: "B", pages: [
            KeyBarPage(name: "One", buttons: [
                KeyBarButton("A", .key("a"), symbol: ""), KeyBarButton("", .key("b")), KeyBarButton("Bad", .key("nope")),
            ]),
            KeyBarPage(name: "Empty", buttons: []),
            KeyBarPage(name: "AllBad", buttons: [KeyBarButton("Z", .zellij("gone"))]),
            KeyBarPage(buttons: [KeyBarButton("Up", .key("up"), symbol: "arrow.up")]),
        ])
        var issues: [ConfigIssue] = []
        let model = KeyBarModel(keyBar: bar, path: "keybars.b", issues: &issues)
        #expect(model.pages.map(\.name) == ["One", nil])
        #expect(model.pages[0].items.map(\.label) == ["A", "?"])
        #expect(model.pages[0].items[0].symbol == nil)
        #expect(model.pages[1].items[0].symbol == "arrow.up")
        #expect(issues.map(\.path) == ["keybars.b.pages[0].buttons[2].action", "keybars.b.pages[2].buttons[0].action"])

        var none: [ConfigIssue] = []
        #expect(KeyBarModel(keyBar: KeyBar(id: "e", name: "E", pages: []), issues: &none).pages.isEmpty)
    }

    @Test func pagerWrapsAndClamps() {
        var pager = KeyBarPager(pageCount: 3)
        #expect(pager.showsPageButton)
        #expect(pager.pageLabel == "1/3")
        pager.next()
        pager.next()
        #expect(pager.index == 2)
        #expect(pager.pageLabel == "3/3")
        pager.next()
        #expect(pager.index == 0)

        pager.next()
        pager.setPageCount(4)
        #expect(pager.index == 1)
        pager.setPageCount(1)
        #expect(pager.index == 0)
        #expect(!pager.showsPageButton)
        pager.next()
        #expect(pager.index == 0)

        var empty = KeyBarPager(pageCount: 0)
        empty.next()
        #expect(empty.index == 0)
        #expect(empty.pageLabel == "")
        #expect(!empty.showsPageButton)
        #expect(KeyBarPager(pageCount: -2).pageCount == 0)
    }

    @Test func layoutScrollsWhenButtonsOverflow() {
        let layout = KeyBarLayout()
        // 10 buttons with 30 pt labels: 42 pt each + 9 gaps of 3 = 447 pt.
        let result = layout.layout(labelWidths: Array(repeating: 30, count: 10), available: 300)
        #expect(result.scrolls)
        #expect(result.widths.allSatisfy { $0 == 42 })
        #expect(result.contentWidth == 447)
        #expect(result.origins[0] == 0)
        #expect(result.origins[1] == 45)
        #expect(result.origins[9] == 405)
    }

    @Test func layoutStretchesAShortPageAcrossTheBar() {
        let layout = KeyBarLayout()
        let result = layout.layout(labelWidths: [30, 30, 30], available: 300)
        #expect(!result.scrolls)
        // Natural 3·42 + 6 = 132; 168 free → +56 each.
        #expect(result.widths == [98, 98, 98])
        #expect(result.contentWidth == 300)
        #expect(result.origins == [0, 101, 202])
    }

    @Test func layoutMinimumWidthAndEdgeCases() {
        let layout = KeyBarLayout()
        #expect(layout.buttonWidth(labelWidth: 5) == layout.minimumButtonWidth)
        #expect(layout.buttonWidth(labelWidth: 40.2) == 53)
        #expect(layout.minimumButtonWidth >= 32)

        let none = layout.layout(labelWidths: [], available: 300)
        #expect(none.widths.isEmpty)
        #expect(none.contentWidth == 0)
        #expect(!none.scrolls)

        // Exactly fitting does not scroll and does not grow.
        let exact = layout.layout(labelWidths: [30, 30], available: 87)
        #expect(!exact.scrolls)
        #expect(exact.widths == [42, 42])

        // The first eight keys of the preset (Esc Tab Ctrl Alt : / ← ↑, label widths at 15 pt)
        // fit a 393 pt portrait phone beside the two fixed buttons (≈ 305 pt for the page).
        let preset: [Double] = [26, 27, 30, 22, 5, 6, 15, 15, 15, 15]
        let fitting = preset.prefix(8).map(layout.buttonWidth(labelWidth:)).reduce(0, +) + layout.spacing * 7
        #expect(fitting <= 305)
    }
}
