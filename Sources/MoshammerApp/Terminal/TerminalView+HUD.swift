#if canImport(UIKit)
import SessionKit
import TerminalCore
import UIKit

/// What sits on top of the terminal: the debug HUD, the toast and the
/// "scrolled" indicator.
extension TerminalView {
    func setUpOverlays() {
        hudLabel.numberOfLines = 0
        hudLabel.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
        hudLabel.textColor = .green
        hudLabel.backgroundColor = UIColor.black.withAlphaComponent(0.75)
        hudLabel.isHidden = true
        hudLabel.isUserInteractionEnabled = false
        addSubview(hudLabel)

        toastLabel.numberOfLines = 0
        // Follows Dynamic Type, up to a size that still fits a phone's width.
        toastLabel.font = UIFontMetrics(forTextStyle: .footnote)
            .scaledFont(for: .systemFont(ofSize: 13, weight: .medium), maximumPointSize: 24)
        toastLabel.adjustsFontForContentSizeCategory = true
        toastLabel.textColor = .white
        toastLabel.textAlignment = .center
        toastLabel.backgroundColor = UIColor.darkGray.withAlphaComponent(0.92)
        toastLabel.layer.cornerRadius = 8
        toastLabel.layer.masksToBounds = true
        toastLabel.isHidden = true
        toastLabel.isUserInteractionEnabled = false
        addSubview(toastLabel)

        scrolledButton.titleLabel?.font = UIFontMetrics(forTextStyle: .footnote)
            .scaledFont(for: .monospacedDigitSystemFont(ofSize: 13, weight: .semibold), maximumPointSize: 20)
        scrolledButton.titleLabel?.adjustsFontForContentSizeCategory = true
        scrolledButton.setTitleColor(.white, for: .normal)
        // Darker than the system blue: white 13 pt text on it reaches WCAG AA.
        scrolledButton.backgroundColor = UIColor.accentFill.withAlphaComponent(0.95)
        scrolledButton.layer.cornerRadius = 18
        scrolledButton.layer.cornerCurve = .continuous
        scrolledButton.isHidden = true
        scrolledButton.isExclusiveTouch = true
        scrolledButton.accessibilityLabel = "Jump to the latest output"
        scrolledButton.addAction(UIAction { [weak self] _ in self?.jumpToBottom() }, for: .touchUpInside)
        addSubview(scrolledButton)
    }

    func layoutOverlays() {
        if !hudLabel.isHidden {
            let size = hudLabel.sizeThatFits(CGSize(width: bounds.width - 16, height: bounds.height))
            hudLabel.frame = CGRect(x: bounds.width - size.width - 4, y: 44, width: size.width, height: size.height)
        }
        var bottom = bounds.height - 8
        if !scrolledButton.isHidden {
            let width = max(72, scrolledButton.intrinsicContentSize.width + 28)
            scrolledButton.frame = CGRect(x: bounds.width - width - 8, y: bottom - 36, width: width, height: 36)
            bottom -= 44
        }
        if !toastLabel.isHidden {
            let size = toastLabel.sizeThatFits(CGSize(width: bounds.width - 48, height: bounds.height))
            toastLabel.frame = CGRect(
                x: (bounds.width - size.width - 16) / 2, y: max(8, bottom - size.height - 16),
                width: size.width + 16, height: size.height + 10)
        }
    }

    // MARK: HUD

    func setHUDVisible(_ visible: Bool) {
        guard visible == hudLabel.isHidden else { return }
        hudLabel.isHidden = !visible
        hudTimer?.invalidate()
        hudTimer = nil
        if visible {
            _ = stats.report(counters: pump?.counters.snapshot)
            hudLabel.text = " measuring… "
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshHUD() }
            }
            RunLoop.main.add(timer, forMode: .common)
            hudTimer = timer
            setNeedsLayout()
        }
    }

    private func refreshHUD() {
        let report = stats.report(counters: pump?.counters.snapshot)
        let metrics = renderer.metrics
        let engineCursor = pump.map { "\($0.engine.cursorPosition.column),\($0.engine.cursorPosition.row)" } ?? "-"
        let grid = appliedGrid ?? TerminalSize(cols: 0, rows: 0)
        let engineSize = pump?.engine.size ?? TerminalSize(cols: 0, rows: 0)
        let fitting = renderer.gridSize(fitting: bounds.size)
        let scroll =
            switch scrollConfiguration.mode {
            case .wheel: "wheel"
            case .scrollback: "scrollback"
            case .keys: "keys"
            }
        hudLabel.text = [
            String(format: " fps %.0f%@ ", report.fps, isIdle ? " (idle)" : ""),
            String(format: " ticks/s %.0f late %d ", report.ticksPerSecond, report.lateTicks),
            String(format: " ms/frame avg %.2f max %.2f ", report.averageFrameMs, report.maxFrameMs),
            String(
                format: " dirty rows/frame %.1f drawn %.1f ", report.dirtyRowsPerFrame,
                report.rasterizedRowsPerFrame),
            " rx \(RenderStats.formatRate(report.bytesReceivedPerSecond)) tx \(RenderStats.formatRate(report.bytesSentPerSecond)) ",
            " holds \(report.totalHolds) (held ticks/s \(report.heldTicks)) ",
            String(
                format: " %dx%d cell %.2fx%.2f @%.0fx ", grid.cols, grid.rows, metrics.cellWidth, metrics.cellHeight,
                metrics.scale),
            // Geometry diagnosis: the grid the view fits now, the one applied
            // to the session, and the engine's. All three agree at rest.
            " grid view \(fitting.cols)x\(fitting.rows) applied \(grid.cols)x\(grid.rows) engine \(engineSize.cols)x\(engineSize.rows) ",
            String(format: " %@ %.1f pt, scroll %@ ", fontChoice.displayName, fontSize, scroll),
            " \((renderer as? CoreTextRenderer)?.geometryDebugDescription ?? "") ",
            // Cursor diagnosis: the engine's live cursor, the cursor of the
            // last drawn frame, and the cursor layer's position in cells.
            // All three agree when the cursor is drawn where it belongs.
            " cursor engine \(engineCursor) \((renderer as? CoreTextRenderer)?.cursorDebugDescription ?? "") ",
        ].joined(separator: "\n")
        setNeedsLayout()
    }

    // MARK: Toast

    /// A short message over the terminal that disappears by itself.
    func showToast(_ text: String) {
        toastLabel.text = text
        toastLabel.isHidden = false
        // The toast is gone after three seconds and is not an accessibility element of its
        // own (the terminal is one element): VoiceOver gets it as an announcement.
        if UIAccessibility.isVoiceOverRunning {
            UIAccessibility.post(notification: .announcement, argument: text.replacingOccurrences(of: "\n", with: " "))
        }
        setNeedsLayout()
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self?.toastLabel.isHidden = true
        }
    }

    // MARK: Scrolled indicator

    /// Shows or hides the "↓ n lines" chip to match the engine's viewport.
    /// Cheap: one engine query, and the views are touched only on a change.
    func refreshScrolledIndicator() {
        let scrollbar = pump?.engine.scrollbar ?? TerminalScrollbar(totalRows: 0, offset: 0, visibleRows: 0)
        let indicator = ScrollbackIndicator(scrollbar: scrollbar)
        guard indicator != scrolledIndicator || indicator.isVisible == scrolledButton.isHidden else { return }
        scrolledIndicator = indicator
        scrolledButton.isHidden = !indicator.isVisible
        if indicator.isVisible { scrolledButton.setTitle(indicator.label, for: .normal) }
        setNeedsLayout()
    }

    /// Back to the live screen (the indicator's tap).
    func jumpToBottom() {
        stopMomentum(endScroll: true)
        pump?.engine.scrollViewportToBottom()
        refreshScrolledIndicator()
        wake()
    }
}
#endif
