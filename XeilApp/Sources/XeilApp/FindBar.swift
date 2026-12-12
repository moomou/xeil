import AppKit

/// Top-pinned find bar: text field, case + regex toggles, match counter,
/// previous/next/close buttons. Pure presentation — search execution and
/// match navigation live in `PDFViewController` (this view just emits
/// callbacks).
final class FindBar: NSView {

    // MARK: - Callbacks (set by PDFViewController)
    var onQueryChanged: ((String) -> Void)?
    var onNext: (() -> Void)?
    var onPrevious: (() -> Void)?
    var onClose: (() -> Void)?
    var onOptionsChanged: (() -> Void)?
    var onSubmit: ((Bool) -> Void)?

    // MARK: - Public state
    private(set) var caseSensitive: Bool = false
    private(set) var regex: Bool = false
    private(set) var fuzzy: Bool = false

    var query: String {
        get { field.stringValue }
        set { field.stringValue = newValue }
    }

    func focusField() {
        window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    func setCounter(current: Int, total: Int, error: Bool = false) {
        if error {
            counter.stringValue = "—"
            counter.textColor = .systemRed
        } else if total == 0 {
            counter.stringValue = field.stringValue.isEmpty ? "" : "0/0"
            counter.textColor = field.stringValue.isEmpty
                ? .secondaryLabelColor : .systemRed
        } else {
            counter.stringValue = "\(current + 1)/\(total)"
            counter.textColor = .secondaryLabelColor
        }
    }

    // MARK: - Subviews
    private let blur = NSVisualEffectView()
    private let field = NSTextField()
    private let caseButton = NSButton()
    private let regexButton = NSButton()
    private let fuzzyButton = NSButton()
    private let counter = NSTextField(labelWithString: "")
    private let prevButton = NSButton()
    private let nextButton = NSButton()
    private let closeButton = NSButton()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        buildUI()
        updateSurfaceColors()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateSurfaceColors()
    }

    private func updateSurfaceColors() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        // Solid backstop behind the visual-effect blur so the bar stays legible
        // even when composited over pure-black dark pages or pure-white light pages.
        layer?.backgroundColor = isDark
            ? NSColor(white: 0.16, alpha: 0.96).cgColor
            : NSColor(white: 0.96, alpha: 0.96).cgColor
        layer?.borderColor = isDark
            ? NSColor(white: 1, alpha: 0.16).cgColor
            : NSColor(white: 0, alpha: 0.14).cgColor
    }

    private func buildUI() {
        blur.translatesAutoresizingMaskIntoConstraints = false
        blur.material = .hudWindow
        blur.blendingMode = .withinWindow
        blur.state = .active
        blur.wantsLayer = true
        blur.layer?.cornerRadius = 8
        blur.layer?.masksToBounds = true
        addSubview(blur)

        field.translatesAutoresizingMaskIntoConstraints = false
        field.placeholderString = "Find"
        field.bezelStyle = .roundedBezel
        field.focusRingType = .none
        field.delegate = self
        field.font = NSFont.systemFont(ofSize: 13)
        field.cell?.sendsActionOnEndEditing = false
        if let cell = field.cell as? NSTextFieldCell {
            cell.usesSingleLineMode = true
            cell.lineBreakMode = .byTruncatingTail
        }

        configureToggle(caseButton, title: "Aa",
                        tooltip: "Match case",
                        action: #selector(toggleCase))
        configureToggle(regexButton, title: ".*",
                        tooltip: "Regular expression",
                        action: #selector(toggleRegex))
        configureToggle(fuzzyButton, title: "~",
                        tooltip: "Fuzzy match (fzf-style subsequence)",
                        action: #selector(toggleFuzzy))

        counter.translatesAutoresizingMaskIntoConstraints = false
        counter.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        counter.textColor = .secondaryLabelColor
        counter.alignment = .right
        counter.setContentHuggingPriority(.required, for: .horizontal)

        configureGlyph(prevButton, symbol: "chevron.up",
                       tooltip: "Previous (⇧⌘G)",
                       action: #selector(prevTapped))
        configureGlyph(nextButton, symbol: "chevron.down",
                       tooltip: "Next (⌘G)",
                       action: #selector(nextTapped))
        configureGlyph(closeButton, symbol: "xmark",
                       tooltip: "Close (Esc)",
                       action: #selector(closeTapped))

        let stack = NSStackView(views: [
            field, caseButton, regexButton, fuzzyButton, counter,
            prevButton, nextButton, closeButton,
        ])
        stack.orientation = .horizontal
        stack.spacing = 6
        stack.alignment = .centerY
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            blur.topAnchor.constraint(equalTo: topAnchor),
            blur.bottomAnchor.constraint(equalTo: bottomAnchor),
            blur.leadingAnchor.constraint(equalTo: leadingAnchor),
            blur.trailingAnchor.constraint(equalTo: trailingAnchor),

            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),

            field.widthAnchor.constraint(greaterThanOrEqualToConstant: 220),
            counter.widthAnchor.constraint(greaterThanOrEqualToConstant: 44),
            heightAnchor.constraint(equalToConstant: 32),
        ])
    }

    private func configureToggle(_ b: NSButton, title: String, tooltip: String,
                                 action: Selector) {
        b.translatesAutoresizingMaskIntoConstraints = false
        b.title = title
        b.bezelStyle = .smallSquare
        b.setButtonType(.toggle)
        b.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        b.toolTip = tooltip
        b.target = self
        b.action = action
        b.setContentHuggingPriority(.required, for: .horizontal)
        b.widthAnchor.constraint(equalToConstant: 28).isActive = true
        b.heightAnchor.constraint(equalToConstant: 20).isActive = true
    }

    private func configureGlyph(_ b: NSButton, symbol: String, tooltip: String,
                                action: Selector) {
        b.translatesAutoresizingMaskIntoConstraints = false
        if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip) {
            b.image = img
        } else {
            b.title = symbol
        }
        b.bezelStyle = .smallSquare
        b.isBordered = false
        b.toolTip = tooltip
        b.target = self
        b.action = action
        b.setContentHuggingPriority(.required, for: .horizontal)
        b.widthAnchor.constraint(equalToConstant: 22).isActive = true
        b.heightAnchor.constraint(equalToConstant: 20).isActive = true
    }

    @objc private func toggleCase() {
        caseSensitive = (caseButton.state == .on)
        onOptionsChanged?()
    }

    @objc private func toggleRegex() {
        regex = (regexButton.state == .on)
        // Regex and fuzzy are mutually exclusive modes — flipping one
        // off the other avoids ambiguous "what does the query mean now"
        // states for the user.
        if regex, fuzzy {
            fuzzy = false
            fuzzyButton.state = .off
        }
        onOptionsChanged?()
    }

    @objc private func toggleFuzzy() {
        fuzzy = (fuzzyButton.state == .on)
        if fuzzy, regex {
            regex = false
            regexButton.state = .off
        }
        onOptionsChanged?()
    }

    @objc private func prevTapped() { onPrevious?() }
    @objc private func nextTapped() { onNext?() }
    @objc private func closeTapped() { onClose?() }
}

extension FindBar: NSTextFieldDelegate {

    /// Live-search as the user types (NSTextField only fires `target/action`
    /// on Enter/end-editing by default).
    func controlTextDidChange(_ obj: Notification) {
        onQueryChanged?(field.stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView,
                 doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            onSubmit?(NSApp.currentEvent?.modifierFlags.contains(.shift) == true)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            onClose?()
            return true
        default:
            return false
        }
    }
}
