#if XEIL_AI_GUIDE
import AppKit

// MARK: - AI Guided Reading — side panel
//
// Right-docked panel: document title + summary, then a scrollable column of
// explanation cards. Purely presentational — it reports card clicks / close /
// retry via closures and is driven by `AIGuideController`.

final class AIGuidePanel: NSView {

    var onSelectPoint: ((Int) -> Void)?
    var onClose: (() -> Void)?
    var onRetry: (() -> Void)?

    static let preferredWidth: CGFloat = 380

    private let background = NSVisualEffectView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let summaryLabel = NSTextField(wrappingLabelWithString: "")
    private let kickerLabel = NSTextField(labelWithString: "AI GUIDED READING")

    private let scroll = NSScrollView()
    private let cardStack = NSStackView()

    private let spinner = NSProgressIndicator()
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let retryButton = NSButton(title: "Try Again", target: nil, action: nil)

    // Bottom "still analyzing" pill shown while later chunks stream in.
    private let streamBar = NSView()
    private let streamSpinner = NSProgressIndicator()
    private let streamLabel = NSTextField(labelWithString: "Analyzing more sections…")

    private var cards: [AIGuideCardView] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        build()
    }
    required init?(coder: NSCoder) { fatalError() }

    // MARK: Build

    private func build() {
        background.material = .sidebar
        background.blendingMode = .behindWindow
        background.state = .active
        background.translatesAutoresizingMaskIntoConstraints = false
        addSubview(background)

        // Header ------------------------------------------------------------
        kickerLabel.font = .systemFont(ofSize: 10, weight: .heavy)
        kickerLabel.textColor = .tertiaryLabelColor
        kickerLabel.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = .systemFont(ofSize: 16, weight: .bold)
        titleLabel.textColor = .labelColor
        titleLabel.maximumNumberOfLines = 3
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.cell?.wraps = true
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        summaryLabel.font = .systemFont(ofSize: 12)
        summaryLabel.textColor = .secondaryLabelColor
        summaryLabel.translatesAutoresizingMaskIntoConstraints = false

        let closeButton = NSButton(title: "✕", target: self, action: #selector(closeTapped))
        closeButton.isBordered = false
        closeButton.font = .systemFont(ofSize: 13, weight: .semibold)
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.setButtonType(.momentaryChange)

        let reanalyzeButton = NSButton(title: "⟳", target: self, action: #selector(retryTapped))
        reanalyzeButton.isBordered = false
        reanalyzeButton.font = .systemFont(ofSize: 14, weight: .semibold)
        reanalyzeButton.contentTintColor = .secondaryLabelColor
        reanalyzeButton.translatesAutoresizingMaskIntoConstraints = false
        reanalyzeButton.setButtonType(.momentaryChange)
        reanalyzeButton.toolTip = "Re-analyze this document"

        background.addSubview(kickerLabel)
        background.addSubview(titleLabel)
        background.addSubview(summaryLabel)
        background.addSubview(closeButton)
        background.addSubview(reanalyzeButton)

        // Cards scroll ------------------------------------------------------
        cardStack.orientation = .vertical
        cardStack.alignment = .leading
        cardStack.distribution = .fill
        cardStack.spacing = 10
        cardStack.translatesAutoresizingMaskIntoConstraints = false
        cardStack.edgeInsets = NSEdgeInsets(top: 4, left: 0, bottom: 12, right: 0)

        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = cardStack
        background.addSubview(scroll)

        // Status (loading / error) -----------------------------------------
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.font = .systemFont(ofSize: 12)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.alignment = .center
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        retryButton.target = self
        retryButton.action = #selector(retryTapped)
        retryButton.bezelStyle = .rounded
        retryButton.isHidden = true
        retryButton.translatesAutoresizingMaskIntoConstraints = false

        background.addSubview(spinner)
        background.addSubview(statusLabel)
        background.addSubview(retryButton)

        // Streaming pill (hidden unless later chunks are still arriving) --------
        streamBar.wantsLayer = true
        streamBar.layer?.cornerRadius = 11
        streamBar.layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.9).cgColor
        streamBar.layer?.borderWidth = 0.5
        streamBar.layer?.borderColor = NSColor.separatorColor.cgColor
        streamBar.translatesAutoresizingMaskIntoConstraints = false
        streamBar.isHidden = true

        streamSpinner.style = .spinning
        streamSpinner.controlSize = .small
        streamSpinner.isDisplayedWhenStopped = false
        streamSpinner.translatesAutoresizingMaskIntoConstraints = false

        streamLabel.font = .systemFont(ofSize: 11, weight: .medium)
        streamLabel.textColor = .secondaryLabelColor
        streamLabel.translatesAutoresizingMaskIntoConstraints = false

        streamBar.addSubview(streamSpinner)
        streamBar.addSubview(streamLabel)
        background.addSubview(streamBar)

        NSLayoutConstraint.activate([
            background.topAnchor.constraint(equalTo: topAnchor),
            background.bottomAnchor.constraint(equalTo: bottomAnchor),
            background.leadingAnchor.constraint(equalTo: leadingAnchor),
            background.trailingAnchor.constraint(equalTo: trailingAnchor),

            kickerLabel.topAnchor.constraint(equalTo: background.topAnchor, constant: 14),
            kickerLabel.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 16),

            closeButton.centerYAnchor.constraint(equalTo: kickerLabel.centerYAnchor),
            closeButton.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -12),
            closeButton.widthAnchor.constraint(equalToConstant: 22),

            reanalyzeButton.centerYAnchor.constraint(equalTo: kickerLabel.centerYAnchor),
            reanalyzeButton.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -4),
            reanalyzeButton.widthAnchor.constraint(equalToConstant: 22),

            titleLabel.topAnchor.constraint(equalTo: kickerLabel.bottomAnchor, constant: 6),
            titleLabel.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 16),
            titleLabel.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -16),

            summaryLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 6),
            summaryLabel.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 16),
            summaryLabel.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -16),

            scroll.topAnchor.constraint(equalTo: summaryLabel.bottomAnchor, constant: 12),
            scroll.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 12),
            scroll.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -8),
            scroll.bottomAnchor.constraint(equalTo: background.bottomAnchor, constant: -8),

            cardStack.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            cardStack.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            cardStack.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            cardStack.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),

            spinner.centerXAnchor.constraint(equalTo: background.centerXAnchor),
            spinner.topAnchor.constraint(equalTo: summaryLabel.bottomAnchor, constant: 40),
            statusLabel.topAnchor.constraint(equalTo: spinner.bottomAnchor, constant: 12),
            statusLabel.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 20),
            statusLabel.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -20),
            retryButton.topAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: 12),
            retryButton.centerXAnchor.constraint(equalTo: background.centerXAnchor),

            streamBar.centerXAnchor.constraint(equalTo: background.centerXAnchor),
            streamBar.bottomAnchor.constraint(equalTo: background.bottomAnchor, constant: -14),
            streamBar.heightAnchor.constraint(equalToConstant: 22),

            streamSpinner.leadingAnchor.constraint(equalTo: streamBar.leadingAnchor, constant: 8),
            streamSpinner.centerYAnchor.constraint(equalTo: streamBar.centerYAnchor),
            streamSpinner.widthAnchor.constraint(equalToConstant: 12),
            streamSpinner.heightAnchor.constraint(equalToConstant: 12),

            streamLabel.leadingAnchor.constraint(equalTo: streamSpinner.trailingAnchor, constant: 6),
            streamLabel.trailingAnchor.constraint(equalTo: streamBar.trailingAnchor, constant: -10),
            streamLabel.centerYAnchor.constraint(equalTo: streamBar.centerYAnchor),
        ])
    }

    // MARK: States

    func showLoading(title: String = "Reading the document…") {
        titleLabel.stringValue = "Analyzing…"
        summaryLabel.stringValue = ""
        clearCards()
        scroll.isHidden = true
        retryButton.isHidden = true
        setStreaming(false)
        statusLabel.stringValue = "\(title)\nThe professor is preparing your guided walkthrough.\nEarly sections appear as they're ready."
        statusLabel.isHidden = false
        spinner.isHidden = false
        spinner.startAnimation(nil)
    }

    func showError(_ message: String) {
        spinner.stopAnimation(nil)
        spinner.isHidden = true
        scroll.isHidden = true
        setStreaming(false)
        titleLabel.stringValue = "Couldn't build the guide"
        summaryLabel.stringValue = ""
        clearCards()
        statusLabel.stringValue = message
        statusLabel.isHidden = false
        retryButton.isHidden = false
    }

    func show(guide: AIGuide, hasHighlight: (Int) -> Bool, streaming: Bool) {
        spinner.stopAnimation(nil)
        spinner.isHidden = true
        statusLabel.isHidden = true
        retryButton.isHidden = true
        scroll.isHidden = false

        titleLabel.stringValue = guide.title
        summaryLabel.stringValue = guide.summary

        // Preserve scroll position across incremental re-renders so streaming
        // chunks don't yank the reader back to the top.
        let savedOffset = scroll.contentView.bounds.origin

        clearCards()
        for (i, point) in guide.points.enumerated() {
            let card = AIGuideCardView(index: i, point: point, linked: hasHighlight(i))
            card.onClick = { [weak self] idx in self?.onSelectPoint?(idx) }
            cards.append(card)
            cardStack.addArrangedSubview(card)
            card.widthAnchor.constraint(equalTo: cardStack.widthAnchor).isActive = true
        }

        setStreaming(streaming)

        if streaming {
            if savedOffset != .zero {
                layoutSubtreeIfNeeded()
                scroll.contentView.scroll(to: savedOffset)
                scroll.reflectScrolledClipView(scroll.contentView)
            }
        } else if let first = cards.first {
            // Final load: show the guide from the top so it never looks empty
            // when the current PDF page has no card. If a card is active for the
            // visible page, the controller's setActivePoint (dispatched after
            // this) scrolls to it instead.
            layoutSubtreeIfNeeded()
            DispatchQueue.main.async { first.scrollToVisible(first.bounds) }
        }
    }

    /// Show/hide the bottom "analyzing more…" pill.
    private func setStreaming(_ active: Bool) {
        streamBar.isHidden = !active
        if active { streamSpinner.startAnimation(nil) } else { streamSpinner.stopAnimation(nil) }
    }

    func setActivePoint(_ index: Int) {
        for card in cards { card.isActive = (card.index == index) }
        guard index >= 0, index < cards.count else { return }
        let card = cards[index]
        // Scroll the card into view. Call scrollToVisible ON THE CARD (its own
        // bounds) — calling it on the clip view with the card's frame uses the
        // wrong coordinate space and silently no-ops. Animate the scroll.
        DispatchQueue.main.async { [weak self] in
            guard self != nil else { return }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.25
                ctx.allowsImplicitAnimation = true
                card.scrollToVisible(card.bounds.insetBy(dx: 0, dy: -48))
            }
        }
    }

    func applyAppearance(dark: Bool) {
        appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        updateLayerColors()
        for card in cards { card.refreshAppearance() }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateLayerColors()
    }

    private func updateLayerColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            streamBar.layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.9).cgColor
            streamBar.layer?.borderColor = NSColor.separatorColor.cgColor
        }
    }

    // MARK: Actions

    @objc private func closeTapped() { onClose?() }
    @objc private func retryTapped() { onRetry?() }

    private func clearCards() {
        for card in cards { cardStack.removeArrangedSubview(card); card.removeFromSuperview() }
        cards.removeAll()
    }
}

// MARK: - Card

/// A single explanation card. Compact and scannable when idle; when selected it
/// expands into a large, high-contrast "professor's note" — the verbatim quote
/// in its highlight color plus the full explanation at a comfortable reading
/// size — so the focused passage is genuinely easy to read.
final class AIGuideCardView: NSView {

    let index: Int
    var onClick: ((Int) -> Void)?

    private let point: AIGuide.Point
    private let importance: AIGuide.Importance
    private let accent: NSColor

    private let colorBar = NSView()
    private let heading = NSTextField(labelWithString: "")
    private let badge = NSTextField(labelWithString: "")
    private let quote = NSTextField(wrappingLabelWithString: "")
    private let explanation = NSTextField(wrappingLabelWithString: "")
    private var colorBarWidth: NSLayoutConstraint!

    var isActive = false {
        didSet { guard oldValue != isActive else { return }; applyState() }
    }

    init(index: Int, point: AIGuide.Point, linked: Bool) {
        self.index = index
        self.point = point
        self.importance = AIGuide.Importance(raw: point.importance)
        self.accent = Self.color(for: importance)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.borderWidth = 1

        colorBar.wantsLayer = true
        colorBar.layer?.backgroundColor = accent.cgColor
        colorBar.layer?.cornerRadius = 2
        colorBar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(colorBar)

        heading.stringValue = point.heading.isEmpty ? "Key idea" : point.heading
        heading.font = .systemFont(ofSize: 13.5, weight: .semibold)
        heading.textColor = .labelColor
        heading.lineBreakMode = .byTruncatingTail
        heading.maximumNumberOfLines = 2
        heading.translatesAutoresizingMaskIntoConstraints = false

        badge.stringValue = "p.\(point.page)"
        badge.font = .systemFont(ofSize: 10.5, weight: .semibold)
        badge.textColor = .tertiaryLabelColor
        badge.toolTip = linked ? nil : "Passage not located in the page text"
        badge.alphaValue = linked ? 1 : 0.6
        badge.translatesAutoresizingMaskIntoConstraints = false
        badge.setContentHuggingPriority(.required, for: .horizontal)
        badge.setContentCompressionResistancePriority(.required, for: .horizontal)

        quote.translatesAutoresizingMaskIntoConstraints = false
        quote.isHidden = point.quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        explanation.translatesAutoresizingMaskIntoConstraints = false

        addSubview(heading)
        addSubview(badge)
        addSubview(quote)
        addSubview(explanation)

        colorBarWidth = colorBar.widthAnchor.constraint(equalToConstant: 3)

        NSLayoutConstraint.activate([
            colorBar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            colorBar.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            colorBar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            colorBarWidth,

            heading.leadingAnchor.constraint(equalTo: colorBar.trailingAnchor, constant: 12),
            heading.topAnchor.constraint(equalTo: topAnchor, constant: 11),

            badge.leadingAnchor.constraint(greaterThanOrEqualTo: heading.trailingAnchor, constant: 8),
            badge.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            badge.firstBaselineAnchor.constraint(equalTo: heading.firstBaselineAnchor),

            quote.leadingAnchor.constraint(equalTo: colorBar.trailingAnchor, constant: 12),
            quote.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            quote.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 6),

            explanation.leadingAnchor.constraint(equalTo: colorBar.trailingAnchor, constant: 12),
            explanation.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            explanation.topAnchor.constraint(equalTo: quote.bottomAnchor, constant: 6),
            explanation.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
        ])

        applyState()
    }

    required init?(coder: NSCoder) { fatalError() }

    static func color(for importance: AIGuide.Importance) -> NSColor {
        switch importance {
        case .key:       return .systemOrange
        case .important: return .systemYellow
        case .note:      return .systemTeal
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyState()
    }

    func refreshAppearance() {
        applyState()
    }

    /// Restyle for the current active state. Selected cards get an accent-tinted
    /// background, a bolder rail, and a larger, higher-contrast explanation with
    /// generous line spacing; idle cards stay compact (quote clipped to one line,
    /// explanation to three) and muted.
    private func applyState() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            heading.font = .systemFont(ofSize: isActive ? 14.5 : 13.5, weight: .semibold)

            // Quote — always in its highlight color; full when active, one line idle.
            quote.maximumNumberOfLines = isActive ? 0 : 1
            quote.cell?.truncatesLastVisibleLine = true
            quote.attributedStringValue = Self.attributed(
                "“\(point.quote)”",
                size: isActive ? 12.5 : 11.5,
                color: accentText, lineSpacing: isActive ? 2 : 0, italic: true)

            // Explanation — the readable payload when selected; a 3-line teaser idle.
            explanation.maximumNumberOfLines = isActive ? 0 : 3
            explanation.cell?.truncatesLastVisibleLine = true
            explanation.attributedStringValue = Self.attributed(
                point.explanation,
                size: isActive ? 14.5 : 12.5,
                color: isActive ? .labelColor : .secondaryLabelColor,
                lineSpacing: isActive ? 4 : 1.5)

            colorBarWidth.constant = isActive ? 4 : 3

            colorBar.layer?.backgroundColor = accent.cgColor
            layer?.backgroundColor = (isActive
                ? accent.withAlphaComponent(0.13)
                : NSColor.labelColor.withAlphaComponent(0.04)).cgColor
            layer?.borderColor = (isActive
                ? accent.withAlphaComponent(0.55)
                : NSColor.clear).cgColor
        }
    }

    /// A readable, slightly desaturated version of the accent for quote text.
    private var accentText: NSColor {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return dark ? accent.blended(withFraction: 0.25, of: .white) ?? accent
                    : accent.blended(withFraction: 0.35, of: .black) ?? accent
    }

    private static func attributed(_ text: String, size: CGFloat, color: NSColor,
                                   lineSpacing: CGFloat, italic: Bool = false) -> NSAttributedString {
        let para = NSMutableParagraphStyle()
        para.lineSpacing = lineSpacing
        // Word-wrapping (not tail-truncation) so multi-line labels wrap to their
        // maximumNumberOfLines; the cell's truncatesLastVisibleLine then adds the
        // ellipsis on the final visible line.
        para.lineBreakMode = .byWordWrapping
        var font = NSFont.systemFont(ofSize: size)
        if italic {
            font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
        }
        return NSAttributedString(string: text, attributes: [
            .font: font, .foregroundColor: color, .paragraphStyle: para,
        ])
    }

    override func mouseDown(with event: NSEvent) {
        onClick?(index)
    }

    // Let the pointer show it's clickable.
    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }
}
#endif
