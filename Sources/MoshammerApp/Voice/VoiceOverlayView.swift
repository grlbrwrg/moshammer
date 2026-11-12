#if canImport(UIKit)
import MoshammerConfig
import SessionKit
import UIKit

/// The compact voice panel above the key bar (PLAN M8). One card with three faces:
///
/// - **Status**: "Preparing…", or the model download with a progress bar. Cancel.
/// - **Listening**: level meter, the language (tap to switch), the live transcript
///   (finalised text solid, tentative text grey; the newest words stay visible), Cancel
///   and Done.
/// - **Review**: an editable text field with the transcript (normal keyboard with
///   autocorrection; no smart quotes or dashes, so what is sent is what is shown),
///   Cancel, Send and Send + ⏎.
///
/// The panel covers the terminal's last rows instead of resizing it (a resize would be
/// sent to the remote program). Everything outside the card stays the terminal's.
@MainActor
final class VoiceOverlayView: UIView {
    enum Content: Equatable {
        case hidden
        /// `progress` 0…1 shows the bar.
        case status(String, progress: Double?)
        case listening(finalized: String, volatile: String, language: VoiceLanguage, finishing: Bool, hold: Hold)
        case review
    }

    /// Push-to-talk: what the finger on the mic key will do when it lifts.
    enum Hold: Equatable {
        /// Not a push-to-talk dictation.
        case none
        /// Releasing sends.
        case held
        /// The finger slid away: releasing discards.
        case cancelArmed
    }

    var onCancel: (() -> Void)?
    var onDone: (() -> Void)?
    var onToggleLanguage: (() -> Void)?
    /// Review: the text and whether Enter follows.
    var onSend: ((String, Bool) -> Void)?

    private(set) var content = Content.hidden

    private let stack = UIStackView()
    private let headerRow = UIStackView()
    private let meter = VoiceLevelView()
    private let languageButton = UIButton(type: .system)
    private let statusLabel = UILabel()
    private let cancelButton = UIButton(type: .system)
    private let doneButton = UIButton(type: .system)
    private let progressView = UIProgressView(progressViewStyle: .default)
    private let transcriptLabel = UILabel()
    private let textView = UITextView()
    private let reviewRow = UIStackView()
    private var textHeight: NSLayoutConstraint?

    private static let textFont = UIFont.preferredFont(forTextStyle: .callout)

    init() {
        super.init(frame: .zero)
        overrideUserInterfaceStyle = .dark
        backgroundColor = UIColor(white: 0.13, alpha: 0.97)
        layer.cornerRadius = 12
        layer.cornerCurve = .continuous
        layer.borderWidth = 1
        layer.borderColor = UIColor(white: 1, alpha: 0.14).cgColor
        isHidden = true
        accessibilityViewIsModal = false

        stack.axis = .vertical
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
        ])

        // Header: meter, language, status … Cancel, Done.
        headerRow.axis = .horizontal
        headerRow.spacing = 8
        headerRow.alignment = .center
        meter.setContentHuggingPriority(.required, for: .horizontal)
        configure(languageButton, title: "EN", weight: .semibold, filled: true)
        languageButton.accessibilityHint = "Switches the dictation language"
        languageButton.addAction(UIAction { [weak self] _ in self?.onToggleLanguage?() }, for: .touchUpInside)
        statusLabel.font = .preferredFont(forTextStyle: .footnote)
        statusLabel.adjustsFontForContentSizeCategory = true
        statusLabel.textColor = .secondaryLabel
        statusLabel.adjustsFontSizeToFitWidth = true
        statusLabel.minimumScaleFactor = 0.8
        statusLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        configure(cancelButton, title: "Cancel", weight: .regular, filled: false)
        cancelButton.addAction(UIAction { [weak self] _ in self?.onCancel?() }, for: .touchUpInside)
        configure(doneButton, title: "Done", weight: .semibold, filled: true)
        doneButton.addAction(UIAction { [weak self] _ in self?.onDone?() }, for: .touchUpInside)
        for view in [meter, languageButton, statusLabel, cancelButton, doneButton] as [UIView] {
            headerRow.addArrangedSubview(view)
        }
        stack.addArrangedSubview(headerRow)

        progressView.progressTintColor = .systemBlue
        stack.addArrangedSubview(progressView)

        transcriptLabel.font = Self.textFont
        transcriptLabel.numberOfLines = 4
        // Long dictations: the newest words are the ones to watch.
        transcriptLabel.lineBreakMode = .byTruncatingHead
        transcriptLabel.adjustsFontForContentSizeCategory = true
        stack.addArrangedSubview(transcriptLabel)

        textView.font = Self.textFont
        textView.adjustsFontForContentSizeCategory = true
        textView.backgroundColor = UIColor(white: 1, alpha: 0.08)
        textView.textColor = .label
        textView.layer.cornerRadius = 8
        textView.layer.cornerCurve = .continuous
        textView.textContainerInset = UIEdgeInsets(top: 8, left: 6, bottom: 8, right: 6)
        textView.keyboardAppearance = .dark
        // Prose: autocorrection and capitalisation help. Quotes and dashes stay as typed.
        textView.autocorrectionType = .yes
        textView.autocapitalizationType = .sentences
        textView.smartQuotesType = .no
        textView.smartDashesType = .no
        textView.smartInsertDeleteType = .no
        textView.accessibilityLabel = "Dictated text"
        let textHeight = textView.heightAnchor.constraint(equalToConstant: 120)
        // Gives way when the keyboard leaves little room (landscape).
        textHeight.priority = .defaultHigh
        self.textHeight = textHeight
        // Below required: a stack view pins hidden arranged views to zero height.
        let minimumHeight = textView.heightAnchor.constraint(greaterThanOrEqualToConstant: 40)
        minimumHeight.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([textHeight, minimumHeight])
        stack.addArrangedSubview(textView)

        // Review buttons: Cancel … Send, Send + ⏎.
        reviewRow.axis = .horizontal
        reviewRow.spacing = 8
        reviewRow.alignment = .center
        let reviewCancel = UIButton(type: .system)
        configure(reviewCancel, title: "Cancel", weight: .regular, filled: false)
        reviewCancel.addAction(UIAction { [weak self] _ in self?.onCancel?() }, for: .touchUpInside)
        let spacer = UIView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let send = UIButton(type: .system)
        configure(send, title: "Send", weight: .semibold, filled: true)
        send.accessibilityHint = "Sends the text without Enter"
        send.addAction(UIAction { [weak self] _ in self?.sendTapped(enter: false) }, for: .touchUpInside)
        let sendEnter = UIButton(type: .system)
        configure(sendEnter, title: "Send + ⏎", weight: .semibold, filled: true)
        sendEnter.accessibilityLabel = "Send and Enter"
        sendEnter.addAction(UIAction { [weak self] _ in self?.sendTapped(enter: true) }, for: .touchUpInside)
        for view in [reviewCancel, spacer, send, sendEnter] { reviewRow.addArrangedSubview(view) }
        stack.addArrangedSubview(reviewRow)

        apply(.hidden)
        updateForSizeClass()
        registerForTraitChanges([UITraitVerticalSizeClass.self]) { (view: VoiceOverlayView, _: UITraitCollection) in
            view.updateForSizeClass()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private func configure(_ button: UIButton, title: String, weight: UIFont.Weight, filled: Bool) {
        var configuration = filled ? UIButton.Configuration.filled() : UIButton.Configuration.plain()
        configuration.title = title
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 10, bottom: 6, trailing: 10)
        configuration.cornerStyle = .medium
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            // Follows Dynamic Type within what the one-row header can hold.
            attributes.font = UIFontMetrics(forTextStyle: .subheadline)
                .scaledFont(for: .systemFont(ofSize: 15, weight: weight), maximumPointSize: 22)
            return attributes
        }
        if filled { configuration.baseBackgroundColor = UIColor(white: 1, alpha: 0.18) }
        configuration.baseForegroundColor = .label
        button.configuration = configuration
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    // MARK: Content

    /// Shows a face of the panel. Entering review does not set the text: see `beginReview`.
    func show(_ new: Content) {
        guard new != content else { return }
        let wasReview = content == .review
        let wasHidden = content == .hidden
        apply(new)
        // The panel appears, or changes its face, without the user touching it: move the
        // VoiceOver cursor to it. Not on every transcript update while listening.
        if UIAccessibility.isVoiceOverRunning, new != .hidden, wasHidden || (new == .review && !wasReview) {
            UIAccessibility.post(notification: .layoutChanged, argument: new == .review ? textView : self)
        }
        if wasReview, new != .review, textView.isFirstResponder { textView.resignFirstResponder() }
    }

    private func apply(_ new: Content) {
        content = new
        isHidden = new == .hidden
        switch new {
        case .hidden:
            break
        case .status(let text, let progress):
            setFaces(header: true, progress: progress != nil, transcript: false, review: false)
            meter.isHidden = true
            languageButton.isHidden = true
            doneButton.isHidden = true
            statusLabel.text = text
            statusLabel.textColor = .secondaryLabel
            progressView.progress = Float(progress ?? 0)
        case .listening(let finalized, let volatile, let language, let finishing, let hold):
            setFaces(header: true, progress: false, transcript: true, review: false)
            meter.isHidden = false
            languageButton.isHidden = false
            doneButton.isHidden = false
            doneButton.isEnabled = !finishing
            languageButton.isEnabled = !finishing
            languageButton.configuration?.title = language.shortLabel
            languageButton.accessibilityLabel = "Language: \(language.displayName)"
            switch hold {
            case .none:
                statusLabel.text = finishing ? "Finishing…" : "Listening…"
                statusLabel.textColor = .secondaryLabel
            case .held:
                statusLabel.text = "Release to send, slide away to cancel"
                statusLabel.textColor = .secondaryLabel
            case .cancelArmed:
                statusLabel.text = "Release to cancel"
                statusLabel.textColor = .systemRed
            }
            // The finger on the mic key is the Done button of a hold.
            doneButton.isHidden = hold != .none
            transcriptLabel.attributedText = Self.transcript(finalized: finalized, volatile: volatile)
            if finishing { meter.level = 0 }
        case .review:
            setFaces(header: false, progress: false, transcript: false, review: true)
        }
    }

    private func setFaces(header: Bool, progress: Bool, transcript: Bool, review: Bool) {
        headerRow.isHidden = !header
        progressView.isHidden = !progress
        transcriptLabel.isHidden = !transcript
        textView.isHidden = !review
        reviewRow.isHidden = !review
    }

    private static func transcript(finalized: String, volatile: String) -> NSAttributedString {
        guard !finalized.isEmpty || !volatile.isEmpty else {
            return NSAttributedString(
                string: "Speak now…", attributes: [.font: textFont, .foregroundColor: UIColor.tertiaryLabel])
        }
        let text = NSMutableAttributedString(
            string: finalized, attributes: [.font: textFont, .foregroundColor: UIColor.label])
        if !volatile.isEmpty {
            text.append(
                NSAttributedString(
                    string: (finalized.isEmpty ? "" : " ") + volatile,
                    attributes: [.font: textFont, .foregroundColor: UIColor.secondaryLabel]))
        }
        return text
    }

    /// The microphone level, 0…1.
    func setLevel(_ level: Float) {
        guard case .listening(_, _, _, false, _) = content else { return }
        meter.level = CGFloat(level)
    }

    // MARK: Review

    /// Shows the review field with `text`, the cursor at its end, and brings up the
    /// keyboard for it.
    func beginReview(text: String) {
        textView.text = text
        show(.review)
        let end = textView.endOfDocument
        textView.selectedTextRange = textView.textRange(from: end, to: end)
        textView.becomeFirstResponder()
        textView.scrollRangeToVisible(NSRange(location: (text as NSString).length, length: 0))
    }

    /// The review field holds the keyboard.
    var isEditing: Bool { textView.isFirstResponder }

    private func sendTapped(enter: Bool) {
        onSend?(textView.text ?? "", enter)
    }

    /// Landscape on a phone: the keyboard leaves a few lines at most.
    private func updateForSizeClass() {
        let compact = traitCollection.verticalSizeClass == .compact
        textHeight?.constant = compact ? 56 : 120
        transcriptLabel.numberOfLines = compact ? 2 : 4
    }
}

/// Five bars that follow the microphone level.
@MainActor
private final class VoiceLevelView: UIView {
    private static let barCount = 5
    private static let barWidth: CGFloat = 3
    private static let barGap: CGFloat = 2

    var level: CGFloat = 0 {
        didSet { if level != oldValue { setNeedsLayout() } }
    }

    private let bars: [UIView] = (0..<barCount).map { _ in UIView() }

    init() {
        super.init(frame: .zero)
        isAccessibilityElement = false
        for bar in bars {
            bar.backgroundColor = .systemRed
            bar.layer.cornerRadius = Self.barWidth / 2
            addSubview(bar)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var intrinsicContentSize: CGSize {
        let count = CGFloat(Self.barCount)
        return CGSize(width: count * Self.barWidth + (count - 1) * Self.barGap, height: 22)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // The middle bars swing further, like a small waveform.
        let weights: [CGFloat] = [0.45, 0.75, 1, 0.75, 0.45]
        for (index, bar) in bars.enumerated() {
            let height = max(Self.barWidth, bounds.height * min(1, level * weights[index] + 0.12))
            bar.frame = CGRect(
                x: CGFloat(index) * (Self.barWidth + Self.barGap), y: (bounds.height - height) / 2,
                width: Self.barWidth, height: height)
        }
    }
}
#endif
