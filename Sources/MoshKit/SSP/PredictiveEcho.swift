/// When typed characters are shown before the server confirms them (ADR 0020).
public enum MoshPrediction: String, Sendable, CaseIterable {
    /// Only while the link is slow enough for it to be felt (the default).
    case adaptive
    /// On every link.
    case always
    /// Never: the screen only shows what the server sent.
    case never
}

/// Local echo prediction: guesses what a keystroke does to the screen, so that it can be
/// shown at once on a slow link, and takes the guess back when the server disagrees
/// (ADR 0020, `docs/mosh.md` "Prediction", rules E-1 … E-14 of `docs/mosh-provenance.md`).
///
/// This value holds the guesses and judges them. It never touches the terminal: ``MoshCore``
/// asks it for the screen to show (``display(on:now:)``: the confirmed host screen with the
/// visible guesses laid over it) and sends the terminal the difference to what it shows.
///
/// - A guess is the cells one keystroke changes and where it leaves the cursor, at absolute
///   positions, made on the confirmed screen plus all guesses before it.
/// - Guesses belong to an *epoch*. A key whose effect is not predicted (Enter, Escape, a
///   control key, …) starts a new one, and so does another row. The guesses of an epoch
///   are shown only once the server has confirmed a printed character of that epoch: what
///   is typed at a password prompt, or into a program that does not echo, is never shown.
/// - A guess is judged when a host state arrives whose echo acknowledgement covers the
///   input state that carried its key: right when the screen holds what was guessed,
///   wrong otherwise. The guesses after a wrong one, or after a key that was not
///   predicted, are made again on the screen the server confirmed.
///
/// Security: holds typed characters for a moment, like the input queue; nothing is logged.
struct PredictiveEcho: Sendable {
    struct Limits: Sendable, Equatable {
        /// `adaptive` shows guesses when the smoothed round trip is above `showAbove`
        /// milliseconds and stops below `hideBelow`. The stock client was seen to start
        /// between 35 and 40 ms (rule E-14); at 35 ms an echo is about 50 ms behind the key.
        var showAbove: Double = 35
        var hideBelow: Double = 25
        /// Unconfirmed guesses are underlined above `flagAbove`, until below `unflagBelow`
        /// (the stock client: from between 85 and 100 ms). At 100 ms a guess waits 150 ms
        /// or more for its verdict.
        var flagAbove: Double = 100
        var unflagBelow: Double = 80
        /// A guess that has waited this long for its verdict shows the link to be slow
        /// right now, whatever the estimate says (loss, an outage, after a wake-up).
        var showAfterWaiting: UInt64 = 250
        var flagAfterWaiting: UInt64 = 500
        /// A key the server holds gets its echo acknowledgement about 50 ms later (rule
        /// S-12). When none came this long (plus two retransmission timeouts) after we
        /// learned that the server holds it, the guesses are withdrawn.
        var echoWait: UInt64 = 500
        /// After a guess that was on screen turned out wrong: for this long an epoch
        /// needs `cautiousConfirmations` confirmed characters instead of one.
        var cautionTime: UInt64 = 5000
        var cautiousConfirmations = 3
        /// More keys than this without a verdict are not predicted.
        var maxPending = 256
        /// A write longer than this is a paste, not typing.
        var maxWriteBytes = 64
    }

    struct Statistics: Equatable, Sendable {
        /// Keys for which a guess was made.
        var guessesMade = 0
        /// Guesses that were on screen before their verdict.
        var guessesShown = 0
        var guessesConfirmed = 0
        /// Guesses withdrawn because the server's screen disagreed or no verdict came.
        var guessesWrong = 0
        /// Times a guess that was on screen had to be taken back.
        var glitches = 0
    }

    private struct Placed: Sendable {
        var row: Int
        var column: Int
        var cell: HostScreen.Cell
        /// The typed character itself (underlined while flagged), not a cell it moved.
        var typed = false
    }

    private struct Guess: Sendable {
        var epoch: Int
        var cells: [Placed]
        var cursorX: Int
        var cursorY: Int
        /// A printed character that is not a blank: only these confirm an epoch.
        var counts: Bool
        var shown = false
    }

    /// One key, in the order typed. `lastByte` counts the key bytes of the session up to
    /// and including this key. Without a guess it is a key whose effect is not predicted;
    /// without a key, something that never will be (a paste, an escape sequence).
    private struct Item: Sendable {
        var lastByte: UInt64
        var typedAt: UInt64
        var key: Key?
        var guess: Guess?
        /// Without a guess: the server already had this key when it made the screen
        /// the guesses after it were made on, so its effect is taken to be in there.
        var settled = false
    }

    private enum Key: Sendable {
        case character(UInt32, width: Int)
        case backspace
        case left
        case right
    }

    var limits = Limits()
    var mode: MoshPrediction {
        didSet {
            guard self.mode != oldValue else { return }
            self.items = []
            self.headWaiting = nil
            self.cursorWasVisible = nil
            self.cursorWasInRow = nil
            self.newEpoch()
        }
    }
    private(set) var statistics = Statistics()

    private var items: [Item] = []
    private var epoch = 0
    /// Confirmed characters per epoch that still matters.
    private var confirmations: [Int: Int] = [:]
    private var cautiousUntil: UInt64 = 0
    private var showing = false
    private var flagging = false
    /// Whether the host had the cursor on when the last guess was made, and the row.
    private var cursorWasVisible: Bool?
    private var cursorWasInRow: Int?
    /// Input states we sent and the key bytes each one covers.
    private var sentStates: [(number: UInt64, upToByte: UInt64)] = []
    /// Key bytes the server holds, and those the remote program has had for a while.
    private var heldBytes: UInt64 = 0
    private var echoedBytes: UInt64 = 0
    /// Since when the server is known to hold the oldest key without a verdict.
    private var headWaiting: (byte: UInt64, since: UInt64)?

    init(mode: MoshPrediction = .adaptive, limits: Limits = Limits()) {
        self.mode = mode
        self.limits = limits
    }

    /// Nothing is guessed and nothing is waited for.
    var isIdle: Bool { self.items.isEmpty }

    /// Drops every guess without a verdict: the context is gone (a new size, the model
    /// off, another mode). What comes next is a new epoch.
    mutating func reset() {
        guard !self.items.isEmpty || self.cursorWasVisible != nil else { return }
        self.items = []
        self.headWaiting = nil
        self.cursorWasVisible = nil
        self.cursorWasInRow = nil
        self.newEpoch()
    }

    /// The input states sent so far are not what the server builds on (resume).
    mutating func forgetSentStates() {
        self.sentStates = []
        self.reset()
    }

    private mutating func newEpoch() {
        self.epoch += 1
        let alive = Set(self.items.compactMap { $0.guess?.epoch })
        self.confirmations = self.confirmations.filter { alive.contains($0.key) }
    }

    // MARK: Typing

    /// The user typed `bytes`; `end` is the count of key bytes of the session including
    /// them. `confirmed` is the newest host screen.
    mutating func typed(_ bytes: [UInt8], endingAtByte end: UInt64, on confirmed: HostScreen, now: UInt64) {
        guard self.mode != .never, !bytes.isEmpty else { return }
        let first = end - UInt64(bytes.count)
        guard bytes.count <= self.limits.maxWriteBytes else {
            self.notPredicted(lastByte: end, key: nil, now: now)
            return
        }
        // The screen as it is with every guess so far: where this key lands.
        var screen = confirmed
        for item in self.items {
            if let guess = item.guess { Self.apply(guess, to: &screen, flagged: false) }
        }
        // What was confirmed in one place says nothing about another. A program that
        // turned the cursor off is probably drawing the screen itself; and every row has
        // to prove itself anew, as in the stock client (`mosh(1)`).
        let visible = confirmed.mode(25)
        if let was = self.cursorWasVisible, was != visible { self.newEpoch() }
        if let row = self.cursorWasInRow, row != screen.cursorY { self.newEpoch() }
        self.cursorWasVisible = visible
        self.cursorWasInRow = screen.cursorY
        for (key, offset) in Self.keys(in: bytes) {
            let lastByte = first + UInt64(offset)
            guard let key, self.items.count < self.limits.maxPending, let guess = self.guess(for: key, on: screen) else {
                self.notPredicted(lastByte: lastByte, key: key, now: now)
                continue
            }
            Self.apply(guess, to: &screen, flagged: false)
            self.items.append(Item(lastByte: lastByte, typedAt: now, key: key, guess: guess))
            self.statistics.guessesMade += 1
        }
    }

    /// A key whose effect we do not know: what follows is a new epoch. It is remembered
    /// until the server's screen shows what it did: guesses before it are judged
    /// differently once the server has it, and guesses after it are made again then.
    /// `settled`: the screen the next guesses are made on is taken to show it already.
    private mutating func notPredicted(lastByte: UInt64, key: Key?, now: UInt64, settled: Bool = false) {
        let full = self.items.count >= self.limits.maxPending
        if let last = self.items.indices.last, self.items[last].guess == nil, self.items[last].settled == settled,
            (self.items[last].key == nil && key == nil) || settled || full
        {
            // Nothing to tell apart later: one entry for all of them.
            self.items[last].lastByte = lastByte
            self.items[last].key = nil
        } else {
            self.items.append(Item(lastByte: lastByte, typedAt: now, key: full ? nil : key, guess: nil, settled: settled))
        }
        self.newEpoch()
    }

    /// The guesses without a verdict were made for a screen that turned out different
    /// (a key before them did something else than guessed, or something we do not
    /// guess at all). They are made again on `confirmed`, as a new epoch. Keys the
    /// server already had when it made that screen may show in it or not: those are not
    /// guessed again, only waited for.
    private mutating func rebuild(on confirmed: HostScreen, now: UInt64) {
        let rest = self.items
        self.items = []
        self.headWaiting = nil
        self.newEpoch()
        var screen = confirmed
        for item in rest {
            if let key = item.key, item.lastByte > self.heldBytes, self.items.count < self.limits.maxPending,
                let guess = self.guess(for: key, on: screen)
            {
                Self.apply(guess, to: &screen, flagged: false)
                self.items.append(Item(lastByte: item.lastByte, typedAt: item.typedAt, key: key, guess: guess))
            } else {
                self.notPredicted(
                    lastByte: item.lastByte, key: item.key, now: item.typedAt, settled: item.lastByte <= self.heldBytes)
            }
        }
    }

    /// The keys in a write, each with the offset of the byte after it. `nil` is a key
    /// that is not predicted.
    private static func keys(in bytes: [UInt8]) -> [(Key?, Int)] {
        var keys: [(Key?, Int)] = []
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            switch byte {
            case 0x20...0x7e:
                keys.append((.character(UInt32(byte), width: 1), index + 1))
                index += 1
            case 0x7f:
                keys.append((.backspace, index + 1))
                index += 1
            case 0x1b:
                // Cursor left and right, in both forms a terminal sends them.
                if index + 2 < bytes.count, bytes[index + 1] == 0x5b || bytes[index + 1] == 0x4f,
                    bytes[index + 2] == 0x43 || bytes[index + 2] == 0x44
                {
                    keys.append((bytes[index + 2] == 0x43 ? .right : .left, index + 3))
                    index += 3
                } else {
                    // Any other sequence: we do not know where it ends.
                    keys.append((nil, bytes.count))
                    index = bytes.count
                }
            case 0xc2...0xf4:
                let length = byte < 0xe0 ? 2 : (byte < 0xf0 ? 3 : 4)
                guard index + length <= bytes.count else {
                    keys.append((nil, bytes.count))
                    index = bytes.count
                    break
                }
                var scalar = UInt32(byte) & (length == 2 ? 0x1f : (length == 3 ? 0x0f : 0x07))
                var valid = true
                for offset in 1..<length {
                    let next = bytes[index + offset]
                    if next & 0xc0 != 0x80 { valid = false }
                    scalar = scalar << 6 | UInt32(next & 0x3f)
                }
                let minimum: UInt32 = length == 2 ? 0x80 : (length == 3 ? 0x800 : 0x10000)
                index += length
                let width = CharacterWidth.width(scalar)
                // Not guessed: what joins the character before it, and regional
                // indicators, which the app's emulator counts differently (rule D-5).
                if valid, scalar >= minimum, scalar >= 0xa0, Unicode.Scalar(scalar) != nil, width > 0,
                    !(0x1f1e6...0x1f1ff).contains(scalar)
                {
                    keys.append((.character(scalar, width: width), index))
                } else {
                    keys.append((nil, index))
                }
            default:
                // Enter, Tab, a control key, a stray byte.
                keys.append((nil, index + 1))
                index += 1
            }
        }
        return keys
    }

    private func guess(for key: Key, on screen: HostScreen) -> Guess? {
        let cols = screen.cols
        let x = screen.cursorX
        let y = screen.cursorY
        guard !screen.wrapPending, y >= 0, y < screen.rows, x >= 0, x < cols else { return nil }
        let row = screen.lines[y]
        func blank(_ column: Int) -> Bool { HostScreen.isBlank(row.cells[column]) }
        // Where the text that starts at `from` ends: the first of two blank cells. `nil`
        // when it runs on to the right margin, where we cannot say what moving it does.
        // The last column is never touched.
        func textEnd(from: Int) -> Int? {
            var end = from
            while end + 2 <= cols - 1 {
                if blank(end), blank(end + 1) { return end }
                end += 1
            }
            return nil
        }
        func movable(_ columns: Range<Int>) -> Bool {
            columns.allSatisfy { row.combining[$0] == nil && row.cells[$0].kind != HostScreen.Cell.spacerHead }
        }
        func empty(like column: Int) -> HostScreen.Cell { HostScreen.Cell(style: row.cells[column].style.erased) }
        var guess = Guess(epoch: self.epoch, cells: [], cursorX: x, cursorY: y, counts: false)
        let under = row.cells[x]

        switch key {
        case .character(let scalar, let width):
            // Never into the last column: what happens at the margin is the program's business.
            guard x + width <= cols - 1 else { return nil }
            var style = HostScreen.Style(foreground: under.style.foreground, background: under.style.background)
            style.attributes = under.style.attributes & (HostScreen.Style.bold | HostScreen.Style.faint | HostScreen.Style.italic)
            if width == 2 {
                guess.cells.append(Placed(row: y, column: x, cell: .init(scalar: scalar, style: style, kind: HostScreen.Cell.wideHead), typed: true))
                guess.cells.append(Placed(row: y, column: x + 1, cell: .init(scalar: 0, style: style, kind: HostScreen.Cell.wideTail), typed: true))
            } else {
                guess.cells.append(Placed(row: y, column: x, cell: .init(scalar: scalar, style: style), typed: true))
            }
            if blank(x), width == 1 || blank(x + 1) {
                // At the end of the text. Not when the cursor would land on something:
                // that is a border, not a place to type.
                guard blank(x + width) else { return nil }
            } else {
                // Inside text: it moves right, as in a shell or an editor that inserts.
                guard under.kind == HostScreen.Cell.narrow || under.kind == HostScreen.Cell.wideHead,
                    let end = textEnd(from: x), movable(x..<end)
                else { return nil }
                for column in x..<end { guess.cells.append(Placed(row: y, column: column + width, cell: row.cells[column])) }
            }
            guess.cursorX = x + width
            guess.counts = scalar != 0x20

        case .backspace:
            guard x > 0, row.cells[x - 1].kind != HostScreen.Cell.spacerHead else { return nil }
            let width = row.cells[x - 1].kind == HostScreen.Cell.wideTail ? 2 : 1
            guard x - width >= 0, row.combining[x - width] == nil,
                width == 1 || row.cells[x - 2].kind == HostScreen.Cell.wideHead
            else { return nil }
            if blank(x) {
                for column in (x - width)..<x { guess.cells.append(Placed(row: y, column: column, cell: empty(like: x))) }
            } else {
                guard under.kind == HostScreen.Cell.narrow || under.kind == HostScreen.Cell.wideHead,
                    let end = textEnd(from: x), movable(x..<end)
                else { return nil }
                for column in x..<end { guess.cells.append(Placed(row: y, column: column - width, cell: row.cells[column])) }
                for column in (end - width)..<end { guess.cells.append(Placed(row: y, column: column, cell: empty(like: end))) }
            }
            guess.cursorX = x - width

        case .left:
            // Only over text: at the start of a line the cursor would not move.
            guard x > 0, !blank(x - 1) else { return nil }
            let width = row.cells[x - 1].kind == HostScreen.Cell.wideTail ? 2 : 1
            guard x - width >= 0 else { return nil }
            guess.cursorX = x - width

        case .right:
            guard !blank(x), under.kind == HostScreen.Cell.narrow || under.kind == HostScreen.Cell.wideHead else { return nil }
            let width = under.kind == HostScreen.Cell.wideHead ? 2 : 1
            guard x + width <= cols - 1 else { return nil }
            guess.cursorX = x + width
        }
        return guess
    }

    /// Whether a cell shows the same character as another, whatever its rendition.
    private static func sameGlyph(_ a: HostScreen.Cell, _ b: HostScreen.Cell) -> Bool {
        if HostScreen.isBlank(a) || HostScreen.isBlank(b) { return HostScreen.isBlank(a) && HostScreen.isBlank(b) }
        return a.scalar == b.scalar && a.kind == b.kind
    }

    /// Lays a guess over a screen. A cell that already shows the guessed character is
    /// left as the server painted it.
    private static func apply(_ guess: Guess, to screen: inout HostScreen, flagged: Bool) {
        for placed in guess.cells {
            guard placed.row < screen.rows, placed.column < screen.cols else { continue }
            let row = screen.lines[placed.row]
            if Self.sameGlyph(row.cells[placed.column], placed.cell), row.combining[placed.column] == nil { continue }
            var cell = placed.cell
            if flagged, placed.typed, !HostScreen.isBlank(cell) { cell.style.attributes |= HostScreen.Style.underline }
            screen.place(cell, row: placed.row, column: placed.column)
        }
        screen.cursorX = min(guess.cursorX, screen.cols - 1)
        screen.cursorY = min(guess.cursorY, screen.rows - 1)
        screen.wrapPending = false
    }

    // MARK: What the server knows

    /// Input state `number` was sent; it covers the key bytes up to `upToByte`.
    mutating func stateSent(_ number: UInt64, upToByte: UInt64) {
        guard self.mode != .never else { return }
        self.sentStates.append((number, upToByte))
        if self.sentStates.count > 128 { self.sentStates.removeFirst(self.sentStates.count - 128) }
    }

    /// The server holds input state `number`.
    mutating func serverHolds(_ number: UInt64, now: UInt64) {
        for state in self.sentStates where state.number <= number { self.heldBytes = max(self.heldBytes, state.upToByte) }
        self.noteHead(now: now)
    }

    private mutating func noteHead(now: UInt64) {
        guard let head = self.items.first, self.heldBytes >= head.lastByte else {
            self.headWaiting = nil
            return
        }
        if self.headWaiting?.byte != head.lastByte { self.headWaiting = (head.lastByte, now) }
    }

    /// A host state arrived: `confirmed` is its screen, and the remote program had seen
    /// the input states up to `echoAck` for a while when the server made it.
    mutating func hostStateArrived(_ confirmed: HostScreen, echoAck: UInt64?, now: UInt64) {
        if let echoAck {
            for state in self.sentStates where state.number <= echoAck {
                self.echoedBytes = max(self.echoedBytes, state.upToByte)
            }
            self.sentStates.removeAll { $0.number <= echoAck && $0.upToByte <= self.heldBytes }
        }
        // The remote program cannot have seen what the server does not hold.
        self.heldBytes = max(self.heldBytes, self.echoedBytes)
        self.judge(confirmed, now: now)
        self.noteHead(now: now)
    }

    private mutating func judge(_ confirmed: HostScreen, now: UInt64) {
        // Something happened that the guesses still waiting did not reckon with.
        var disturbed = false
        while let head = self.items.first, head.lastByte <= self.echoedBytes {
            guard head.guess != nil else {
                self.items.removeFirst()
                if !head.settled { disturbed = true }
                continue
            }
            // The guesses up to the next key that was not predicted.
            let run = self.items.prefix { $0.guess != nil }
            let covered = run.prefix { $0.lastByte <= self.echoedBytes }.count
            // The server may have passed on more keys than the acknowledgement says
            // (it waits before it acknowledges): the screen may show those too.
            let candidates = run.prefix { $0.lastByte <= self.heldBytes }.count
            var expected: [Int: HostScreen.Cell] = [:]
            var matched = false
            for (index, item) in run.prefix(candidates).enumerated() {
                guard let guess = item.guess else { break }
                for placed in guess.cells { expected[placed.row * confirmed.cols + placed.column] = placed.cell }
                guard index + 1 >= covered else { continue }
                if Self.matches(expected, cursorX: guess.cursorX, cursorY: guess.cursorY, confirmed) {
                    matched = true
                    break
                }
            }
            if matched {
                for item in run.prefix(covered) {
                    guard let guess = item.guess else { continue }
                    if guess.counts { self.confirmations[guess.epoch, default: 0] += 1 }
                    self.statistics.guessesConfirmed += 1
                }
                self.items.removeFirst(covered)
                continue
            }
            // The key after these guesses was not predicted. When the server holds it, the
            // screen may already show what it did, and says nothing about the guesses.
            if run.count < self.items.count, !self.items[run.count].settled, self.items[run.count].lastByte <= self.heldBytes {
                self.items.removeFirst(run.count)
                disturbed = true
                continue
            }
            self.noteWithdrawal(now: now)
            self.statistics.guessesWrong += covered
            self.items.removeFirst(covered)
            disturbed = true
            break
        }
        guard disturbed else { return }
        if self.items.isEmpty {
            self.headWaiting = nil
            self.newEpoch()
        } else {
            self.rebuild(on: confirmed, now: now)
        }
    }

    private static func matches(_ expected: [Int: HostScreen.Cell], cursorX: Int, cursorY: Int, _ screen: HostScreen) -> Bool {
        guard screen.cursorX == cursorX, screen.cursorY == cursorY else { return false }
        for (position, cell) in expected {
            let row = position / screen.cols
            guard row < screen.rows else { return false }
            guard Self.sameGlyph(screen.lines[row].cells[position % screen.cols], cell) else { return false }
        }
        return true
    }

    /// Guesses are about to leave the screen because one was wrong: when any of them was
    /// on screen, the next epochs need more proof.
    private mutating func noteWithdrawal(now: UInt64) {
        guard self.items.contains(where: { $0.guess?.shown == true }) else { return }
        self.statistics.glitches += 1
        self.cautiousUntil = now + self.limits.cautionTime
    }

    // MARK: Time and the link

    private var oldestGuess: UInt64? { self.items.first { $0.guess != nil }?.typedAt }

    /// Takes the round-trip estimate (`nil`: none right now, the last decision stands)
    /// and withdraws guesses whose verdict is overdue.
    mutating func tick(smoothedRoundTrip: Double?, retransmissionTimeout: UInt64, on confirmed: HostScreen, now: UInt64) {
        if let waiting = self.headWaiting, now >= waiting.since + self.limits.echoWait + 2 * retransmissionTimeout {
            // No verdict on what the server has had for so long: it will not come. The
            // keys it holds are given up, the others guessed again.
            self.noteWithdrawal(now: now)
            self.statistics.guessesWrong += self.items.prefix { $0.lastByte <= self.heldBytes }.count { $0.guess != nil }
            self.items.removeAll { $0.lastByte <= self.heldBytes }
            self.rebuild(on: confirmed, now: now)
        }
        let waited = self.oldestGuess.map { now > $0 ? now - $0 : 0 } ?? 0
        if let srtt = smoothedRoundTrip {
            if srtt > self.limits.showAbove {
                self.showing = true
            } else if srtt < self.limits.hideBelow {
                self.showing = false
            }
            if srtt > self.limits.flagAbove {
                self.flagging = true
            } else if srtt < self.limits.unflagBelow {
                self.flagging = false
            }
        }
        if waited >= self.limits.showAfterWaiting { self.showing = true }
        if waited >= self.limits.flagAfterWaiting { self.flagging = true }
    }

    /// The process was suspended: the wait for a verdict starts again.
    mutating func resumedAfterPause(now: UInt64) {
        if let waiting = self.headWaiting { self.headWaiting = (waiting.byte, now) }
    }

    /// When ``tick(smoothedRoundTrip:retransmissionTimeout:on:now:)`` has something to do
    /// without any other input.
    func nextDeadline(retransmissionTimeout: UInt64) -> UInt64? {
        var deadline: UInt64?
        func earlier(_ time: UInt64) { deadline = min(deadline ?? time, time) }
        if let waiting = self.headWaiting { earlier(waiting.since + self.limits.echoWait + 2 * retransmissionTimeout) }
        if self.mode != .never, let oldest = self.oldestGuess {
            if !self.showing, self.mode == .adaptive { earlier(oldest + self.limits.showAfterWaiting) }
            if !self.flagging { earlier(oldest + self.limits.flagAfterWaiting) }
        }
        return deadline
    }

    // MARK: Display

    private func isVisible(_ guess: Guess, now: UInt64) -> Bool {
        guard self.mode == .always || (self.mode == .adaptive && self.showing) else { return false }
        let needed = now < self.cautiousUntil ? self.limits.cautiousConfirmations : 1
        return self.confirmations[guess.epoch, default: 0] >= needed
    }

    /// The screen to show: `confirmed` with the visible guesses over it, the cursor where
    /// the last of them leaves it. `nil` when that is `confirmed` itself.
    mutating func display(on confirmed: HostScreen, now: UInt64) -> HostScreen? {
        var screen = confirmed
        var any = false
        for index in self.items.indices {
            guard let guess = self.items[index].guess, self.isVisible(guess, now: now) else { break }
            Self.apply(guess, to: &screen, flagged: self.flagging)
            any = true
            if !guess.shown {
                self.items[index].guess?.shown = true
                self.statistics.guessesShown += 1
            }
        }
        guard any, screen != confirmed else { return nil }
        return screen
    }
}
