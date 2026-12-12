import AppKit

/// Floating annotation toolbar overlaid on top of the PDF view.
///
/// Skim-inspired: a translucent rounded HUD pinned to the top-center of
/// the reader (by default), hosting one-tap actions that operate on the
/// current PDF selection. Toggle visibility with View → Toggle
/// Annotation Toolbar (⌘T).
///
/// A small grip handle on the left side is the *only* draggable region;
/// clicking anywhere on a button just activates it.
final class AnnotationToolbar: NSView {

    struct Tool {
        let symbol: String
        let tooltip: String
        let action: Selector
        let tint: NSColor?
    }

    static let tools: [Tool] = [
        Tool(symbol: "highlighter", tooltip: "Highlighter — click to arm, then drag-select text",
             action: #selector(PDFViewController.toolbarHighlight),
             tint: .systemYellow),
        Tool(symbol: "underline", tooltip: "Underline — click to arm, then drag-select text",
             action: #selector(PDFViewController.toolbarUnderline),
             tint: .systemBlue),
        Tool(symbol: "strikethrough", tooltip: "Strikethrough — click to arm, then drag-select text",
             action: #selector(PDFViewController.toolbarStrikethrough),
             tint: .systemRed),
        Tool(symbol: "note.text", tooltip: "Sticky note — click to arm, then click in the page",
             action: #selector(PDFViewController.toolbarStickyNote),
             tint: .systemOrange),
        Tool(symbol: "eraser", tooltip: "Eraser — click to arm, then click or drag-select annotations",
             action: #selector(PDFViewController.toolbarEraser),
             tint: .secondaryLabelColor),
    ]

    /// Where button clicks go. Set by the host (PDFViewController) so
    /// dispatch is direct and doesn't depend on the responder chain.
    weak var actionTarget: AnyObject? {
        didSet { bindActionTarget() }
    }

    /// Symbol name of the currently-armed tool, e.g. "highlighter". The
    /// matching button renders with a colored background ring so the user
    /// knows what tool is armed.
    var activeToolKey: String? {
        didSet { refreshActiveStyles() }
    }

    private var buttonsBySymbol: [String: NSButton] = [:]

    /// Called continuously while dragging the grip with the new origin
    /// (in the superview's coordinate space).
    var onDrag: ((CGPoint) -> Void)?
    var onDragEnd: (() -> Void)?
    var onResetPosition: (() -> Void)?

    private let effect = NSVisualEffectView()
    private let grip = GripHandleView()
    private let buttonStack = NSStackView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.4).cgColor

        effect.material = .hudWindow
        effect.state = .active
        effect.blendingMode = .withinWindow
        effect.translatesAutoresizingMaskIntoConstraints = false
        addSubview(effect)
        NSLayoutConstraint.activate([
            effect.topAnchor.constraint(equalTo: topAnchor),
            effect.bottomAnchor.constraint(equalTo: bottomAnchor),
            effect.leadingAnchor.constraint(equalTo: leadingAnchor),
            effect.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])

        grip.translatesAutoresizingMaskIntoConstraints = false
        grip.onDrag = { [weak self] origin in self?.onDrag?(origin) }
        grip.onDragEnd = { [weak self] in self?.onDragEnd?() }
        grip.onResetPosition = { [weak self] in self?.onResetPosition?() }
        addSubview(grip)

        buttonStack.translatesAutoresizingMaskIntoConstraints = false
        buttonStack.orientation = .horizontal
        buttonStack.spacing = 4
        buttonStack.edgeInsets = NSEdgeInsets(top: 6, left: 4, bottom: 6, right: 10)
        addSubview(buttonStack)

        NSLayoutConstraint.activate([
            grip.leadingAnchor.constraint(equalTo: leadingAnchor),
            grip.topAnchor.constraint(equalTo: topAnchor),
            grip.bottomAnchor.constraint(equalTo: bottomAnchor),
            grip.widthAnchor.constraint(equalToConstant: 16),

            buttonStack.leadingAnchor.constraint(equalTo: grip.trailingAnchor),
            buttonStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            buttonStack.topAnchor.constraint(equalTo: topAnchor),
            buttonStack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        buildButtons()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func buildButtons() {
        for (i, tool) in AnnotationToolbar.tools.enumerated() {
            if i == AnnotationToolbar.tools.count - 1 {
                let sep = NSBox()
                sep.boxType = .separator
                sep.translatesAutoresizingMaskIntoConstraints = false
                sep.widthAnchor.constraint(equalToConstant: 1).isActive = true
                sep.heightAnchor.constraint(equalToConstant: 22).isActive = true
                buttonStack.addArrangedSubview(sep)
            }
            buttonStack.addArrangedSubview(makeButton(for: tool))
        }
    }

    private func makeButton(for tool: Tool) -> NSButton {
        let img: NSImage = NSImage(systemSymbolName: tool.symbol, accessibilityDescription: tool.tooltip)
            ?? NSImage(named: NSImage.actionTemplateName)!
        let b: NSButton
        if let tint = tool.tint {
            img.isTemplate = false
            let cfg = NSImage.SymbolConfiguration(pointSize: 16, weight: .medium)
                .applying(.init(hierarchicalColor: tint))
            let tinted = img.withSymbolConfiguration(cfg) ?? img
            b = makeButton(image: tinted, tooltip: tool.tooltip, action: tool.action)
        } else {
            b = makeButton(image: img, tooltip: tool.tooltip, action: tool.action)
        }
        buttonsBySymbol[tool.symbol] = b
        return b
    }

    private func makeButton(image: NSImage, tooltip: String, action: Selector) -> NSButton {
        let b = NSButton(image: image, target: actionTarget, action: action)
        b.bezelStyle = .accessoryBarAction
        b.isBordered = false
        b.imageScaling = .scaleProportionallyUpOrDown
        b.toolTip = tooltip
        b.translatesAutoresizingMaskIntoConstraints = false
        b.widthAnchor.constraint(equalToConstant: 32).isActive = true
        b.heightAnchor.constraint(equalToConstant: 28).isActive = true
        b.wantsLayer = true
        b.layer?.cornerRadius = 6
        b.layer?.cornerCurve = .continuous
        return b
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.4).cgColor
            refreshActiveStyles()
        }
        grip.needsDisplay = true
    }

    /// Apply the active-tool background ring.
    private func refreshActiveStyles() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            for (symbol, button) in buttonsBySymbol {
                if symbol == activeToolKey {
                    button.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.28).cgColor
                    button.layer?.borderWidth = 1
                    button.layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.85).cgColor
                } else {
                    button.layer?.backgroundColor = NSColor.clear.cgColor
                    button.layer?.borderWidth = 0
                }
            }
        }
    }

    private func bindActionTarget() {
        for v in buttonStack.arrangedSubviews {
            if let b = v as? NSButton { b.target = actionTarget }
        }
    }
}

// MARK: - Grip drag handle

/// A vertical "grip" stripe rendered with six dots. Clicks and
/// drags here move the parent toolbar; the rest of the toolbar's area
/// is reserved for buttons.
final class GripHandleView: NSView {
    var onDrag: ((CGPoint) -> Void)?
    var onDragEnd: (() -> Void)?
    var onResetPosition: (() -> Void)?

    private var dragMouse: CGPoint = .zero
    private var isDragging = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        // Render six dots in a 2x3 grid as a clear "grippable" affordance.
        let dotColor = NSColor.labelColor.withAlphaComponent(0.55)
        dotColor.setFill()
        let cx = bounds.midX
        let cy = bounds.midY
        let dotR: CGFloat = 1.8
        let rowSpacing: CGFloat = 6
        let colSpacing: CGFloat = 4
        for row in -1...1 {
            for col in 0...1 {
                let x = cx + (CGFloat(col) - 0.5) * colSpacing
                let y = cy + CGFloat(row) * rowSpacing
                let r = NSRect(x: x - dotR, y: y - dotR, width: dotR * 2, height: dotR * 2)
                NSBezierPath(ovalIn: r).fill()
            }
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .openHand)
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount >= 2 {
            onResetPosition?()
            return
        }
        isDragging = true
        dragMouse = event.locationInWindow
        NSCursor.closedHand.push()
    }
    override func mouseDragged(with event: NSEvent) {
        guard isDragging else { return }
        let now = event.locationInWindow
        // Window coords: y increases UP. Top-anchor.constant uses
        // top-DOWN measurement, so flip dy. dx is left-right unchanged.
        let dx = now.x - dragMouse.x
        let dy = dragMouse.y - now.y
        dragMouse = now    // incremental deltas so we don't accumulate float drift
        onDrag?(CGPoint(x: dx, y: dy))
    }
    override func mouseUp(with event: NSEvent) {
        guard isDragging else { return }
        isDragging = false
        NSCursor.pop()
        onDragEnd?()
    }
}
