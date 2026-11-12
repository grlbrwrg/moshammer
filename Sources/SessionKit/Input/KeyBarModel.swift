import MoshammerConfig
import TerminalCore

/// One button of the key bar, ready for the UI.
public struct KeyBarItem: Hashable, Sendable {
    /// The text on the button; the accessibility label when a symbol is shown.
    public var label: String
    /// SF Symbol name to draw instead of the label, if the device has it.
    public var symbol: String?
    /// What a press performs. `nil` only for the arrow pad button, which sends nothing itself:
    /// it shows and hides `padKeys`.
    public var action: TerminalAction?
    /// The sticky modifier this button toggles and whose state it shows.
    public var modifier: StickyModifierKey?
    /// Held down, the key repeats after a delay (arrows, Backspace, …).
    public var repeats: Bool
    /// The keys of the arrow pad this button opens, in the order of `ArrowPadKey.allCases`
    /// (up, left, down, right). Empty for every ordinary key.
    public var padKeys: [KeyBarItem]

    public init(label: String, symbol: String? = nil, action: TerminalAction) {
        self.label = label
        self.symbol = symbol
        self.action = action
        if case .modifier(let key) = action { modifier = key } else { modifier = nil }
        repeats = Self.repeats(action)
        padKeys = []
    }

    private init(label: String, symbol: String?, padKeys: [KeyBarItem]) {
        self.label = label
        self.symbol = symbol
        action = nil
        modifier = nil
        repeats = false
        self.padKeys = padKeys
    }

    /// The arrow pad button (config action `"dpad"`). Its four keys are ordinary key items
    /// with the plain arrow key actions, exactly what `{ key = "up" }` … buttons map to, so
    /// they go through the same input path: sticky modifiers apply and are consumed, the
    /// encoder honours application cursor mode, and they repeat while held.
    public static func arrowPad(label: String, symbol: String? = nil) -> KeyBarItem {
        KeyBarItem(
            label: label, symbol: symbol,
            padKeys: ArrowPadKey.allCases.map { KeyBarItem(label: $0.label, action: .key(KeyEvent($0.key))) })
    }

    /// True for the button that opens the arrow pad.
    public var isArrowPad: Bool { !padKeys.isEmpty }

    /// Keys worth repeating: one press moves or deletes by one unit. Everything else (Esc, Tab,
    /// characters, macros, sequences) fires once per press.
    public static func repeats(_ action: TerminalAction) -> Bool {
        guard case .key(let event) = action else { return false }
        switch event.key {
        case .arrowUp, .arrowDown, .arrowLeft, .arrowRight, .backspace, .delete, .pageUp, .pageDown: return true
        default: return false
        }
    }
}

public struct KeyBarPageModel: Hashable, Sendable {
    public var name: String?
    public var items: [KeyBarItem]

    public init(name: String? = nil, items: [KeyBarItem]) {
        self.name = name
        self.items = items
    }
}

/// A profile's key bar as the UI shows it: pages of buttons with runtime actions.
public struct KeyBarModel: Hashable, Sendable {
    public var pages: [KeyBarPageModel]

    public init(pages: [KeyBarPageModel] = []) {
        self.pages = pages
    }

    /// Maps a config key bar. Buttons whose action cannot be mapped are left out (with an
    /// issue), and so are pages that end up without buttons.
    public init(
        keyBar: KeyBar, zellijActions: [String: Action] = [:], path: String = "keybars", issues: inout [ConfigIssue]
    ) {
        var pages: [KeyBarPageModel] = []
        for (pageIndex, page) in keyBar.pages.enumerated() {
            var items: [KeyBarItem] = []
            for (buttonIndex, button) in page.buttons.enumerated() {
                let buttonPath = "\(path).pages[\(pageIndex)].buttons[\(buttonIndex)]"
                let symbol = button.symbol.flatMap { $0.isEmpty ? nil : $0 }
                if button.action.kind == .dpad {
                    let label = button.label.isEmpty ? ArrowPadKey.fallbackButtonLabel : button.label
                    items.append(.arrowPad(label: label, symbol: symbol))
                    continue
                }
                guard let action = ActionMapping.terminalAction(
                    for: button.action, zellijActions: zellijActions, path: "\(buttonPath).action", issues: &issues)
                else { continue }
                let label = button.label.isEmpty ? "?" : button.label
                items.append(KeyBarItem(label: label, symbol: symbol, action: action))
            }
            if !items.isEmpty { pages.append(KeyBarPageModel(name: page.name, items: items)) }
        }
        self.pages = pages
    }
}

/// Which page of the key bar is showing.
///
/// Pages are switched with a button at the bar's edge, never by swiping: a horizontal drag
/// scrolls the buttons of the current page.
public struct KeyBarPager: Hashable, Sendable {
    public private(set) var pageCount: Int
    public private(set) var index = 0

    public init(pageCount: Int) {
        self.pageCount = max(0, pageCount)
    }

    /// A page button is only worth its space with more than one page.
    public var showsPageButton: Bool { pageCount > 1 }

    /// "1/2": the showing page and the page count.
    public var pageLabel: String { pageCount == 0 ? "" : "\(index + 1)/\(pageCount)" }

    /// Goes to the next page, wrapping around.
    public mutating func next() {
        guard pageCount > 0 else { return }
        index = (index + 1) % pageCount
    }

    /// A new bar: keeps the page if it still exists, otherwise shows the first.
    public mutating func setPageCount(_ count: Int) {
        pageCount = max(0, count)
        if index >= pageCount { index = 0 }
    }
}

/// Horizontal layout of one key bar page. Pure, so it is tested on Linux; the view only
/// measures labels and applies the frames.
public struct KeyBarLayout: Hashable, Sendable {
    /// Narrowest button, points. Arrow and punctuation keys are this wide.
    public var minimumButtonWidth = 32.0
    /// Space on each side of a label. Compact, so that about eight short keys fit a portrait
    /// phone beside the two fixed buttons.
    public var horizontalPadding = 6.0
    public var spacing = 3.0

    public init() {}

    public struct Result: Hashable, Sendable {
        /// x of each button, in content coordinates.
        public var origins: [Double]
        public var widths: [Double]
        /// Total width; wider than the available width when the page scrolls.
        public var contentWidth: Double
        public var scrolls: Bool
    }

    /// The width of a button for its measured label (or symbol) width.
    public func buttonWidth(labelWidth: Double) -> Double {
        max(minimumButtonWidth, (labelWidth + 2 * horizontalPadding).rounded(.up))
    }

    /// Lays buttons out left to right. When they do not fill `available`, the free space is
    /// shared equally, so a short page still spans the bar; when they overflow, they keep their
    /// natural widths and the page scrolls.
    public func layout(labelWidths: [Double], available: Double) -> Result {
        var widths = labelWidths.map(buttonWidth(labelWidth:))
        guard !widths.isEmpty else { return Result(origins: [], widths: [], contentWidth: 0, scrolls: false) }
        let gaps = spacing * Double(widths.count - 1)
        let natural = widths.reduce(0, +) + gaps
        let scrolls = natural > available + 0.5
        if !scrolls {
            let extra = ((available - natural) / Double(widths.count)).rounded(.down)
            if extra > 0 { widths = widths.map { $0 + extra } }
        }
        var origins: [Double] = []
        var x = 0.0
        for width in widths {
            origins.append(x)
            x += width + spacing
        }
        return Result(origins: origins, widths: widths, contentWidth: x - spacing, scrolls: scrolls)
    }
}
