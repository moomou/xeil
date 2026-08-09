import AppKit

struct VimLinkHintPresentation {
    let label: String
    let rect: NSRect
}

/// Non-interactive overlay for Vimium link labels, command-queue feedback,
/// transient messages, and the `?` key reference.
final class VimModeOverlay: NSView {
    private var hints: [VimLinkHintPresentation] = []
    private var hintPrefix = ""
    private var commandQueue = ""
    private var message = ""
    private var helpVisible = false
    private var messageTimer: DispatchWorkItem?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func showHints(_ newHints: [VimLinkHintPresentation], prefix: String = "") {
        hints = newHints
        hintPrefix = prefix
        refresh()
    }

    func updateHintPrefix(_ prefix: String) {
        hintPrefix = prefix
        refresh()
    }

    func hideHints() {
        hints = []
        hintPrefix = ""
        refresh()
    }

    func showCommandQueue(_ queue: String) {
        commandQueue = queue
        refresh()
    }

    func clearCommandQueue() {
        commandQueue = ""
        refresh()
    }

    func setHelpVisible(_ visible: Bool) {
        helpVisible = visible
        refresh()
    }

    func showMessage(_ text: String) {
        messageTimer?.cancel()
        message = text
        refresh()
        let work = DispatchWorkItem { [weak self] in
            self?.message = ""
            self?.refresh()
        }
        messageTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    private func refresh() {
        isHidden = hints.isEmpty && commandQueue.isEmpty && message.isEmpty && !helpVisible
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if helpVisible { drawHelp() }
        if !hints.isEmpty { drawHints() }
        if !commandQueue.isEmpty {
            drawPill(commandQueue, at: .init(x: bounds.maxX - 18, y: bounds.maxY - 18),
                     horizontalAnchor: .right)
        }
        if !message.isEmpty {
            drawPill(message, at: .init(x: 18, y: bounds.maxY - 18),
                     horizontalAnchor: .left)
        }
    }

    private func drawHints() {
        let visibleHints = hints.filter { $0.label.hasPrefix(hintPrefix) }
        for hint in visibleHints {
            NSColor.systemYellow.withAlphaComponent(0.5).setStroke()
            let outline = NSBezierPath(roundedRect: hint.rect.insetBy(dx: -1, dy: -1),
                                       xRadius: 3, yRadius: 3)
            outline.lineWidth = 2
            outline.stroke()

            let text = NSMutableAttributedString(
                string: hint.label.uppercased(),
                attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .bold),
                    .foregroundColor: NSColor.black,
                ])
            if !hintPrefix.isEmpty {
                text.addAttribute(.foregroundColor, value: NSColor.systemRed,
                                  range: NSRange(location: 0, length: hintPrefix.count))
            }
            let textSize = text.size()
            let badgeSize = NSSize(width: textSize.width + 9, height: textSize.height + 5)
            let x = min(max(4, hint.rect.minX), max(4, bounds.maxX - badgeSize.width - 4))
            let y = min(max(4, hint.rect.minY), max(4, bounds.maxY - badgeSize.height - 4))
            let badgeRect = NSRect(origin: .init(x: x, y: y), size: badgeSize)
            NSColor(calibratedRed: 1.0, green: 0.84, blue: 0.28, alpha: 0.98).setFill()
            NSColor(calibratedWhite: 0.1, alpha: 0.85).setStroke()
            let badge = NSBezierPath(roundedRect: badgeRect, xRadius: 4, yRadius: 4)
            badge.lineWidth = 1
            badge.fill()
            badge.stroke()
            text.draw(at: .init(x: badgeRect.minX + 4.5, y: badgeRect.minY + 2.5))
        }
    }

    private enum HorizontalAnchor { case left, right }

    private func drawPill(_ value: String, at point: NSPoint, horizontalAnchor: HorizontalAnchor) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let size = (value as NSString).size(withAttributes: attributes)
        let width = size.width + 18
        let height = size.height + 10
        let x = horizontalAnchor == .right ? point.x - width : point.x
        let rect = NSRect(x: x, y: point.y - height, width: width, height: height)
        NSColor(calibratedWhite: 0.08, alpha: 0.9).setFill()
        NSColor(calibratedWhite: 1, alpha: 0.18).setStroke()
        let path = NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7)
        path.lineWidth = 1
        path.fill()
        path.stroke()
        (value as NSString).draw(at: .init(x: rect.minX + 9, y: rect.minY + 5),
                                 withAttributes: attributes)
    }

    private func drawHelp() {
        NSColor(calibratedWhite: 0, alpha: 0.38).setFill()
        bounds.fill()

        let cardWidth = min(680, max(360, bounds.width - 48))
        let cardHeight = min(470, max(340, bounds.height - 48))
        let card = NSRect(
            x: (bounds.width - cardWidth) / 2,
            y: (bounds.height - cardHeight) / 2,
            width: cardWidth,
            height: cardHeight)
        NSColor(calibratedWhite: 0.10, alpha: 0.97).setFill()
        NSColor(calibratedWhite: 1, alpha: 0.2).setStroke()
        let cardPath = NSBezierPath(roundedRect: card, xRadius: 12, yRadius: 12)
        cardPath.lineWidth = 1
        cardPath.fill()
        cardPath.stroke()

        let titleAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 20, weight: .bold),
            .foregroundColor: NSColor.white,
        ]
        ("Xeil Vim Navigation" as NSString).draw(
            at: .init(x: card.minX + 24, y: card.minY + 20),
            withAttributes: titleAttributes)

        let left: [(String, String)] = [
            ("h  j  k  l", "scroll left / down / up / right"),
            ("d / u", "scroll half-page down / up"),
            ("Space / ⇧Space", "scroll a full page down / up"),
            ("gg / G", "top / bottom of document"),
            ("zH / zL", "far left / far right"),
            ("[[ / ]]", "previous / next PDF page"),
            ("5j, 3]]", "repeat a command with a count"),
        ]
        let right: [(String, String)] = [
            ("f", "show hints for visible PDF links"),
            ("/", "find; Enter returns to navigation"),
            ("n / N", "next / previous find match"),
            ("H / L", "back / forward in link history"),
            ("J / K", "previous / next document window"),
            ("r / o", "refresh / open a PDF"),
            ("yy", "copy the current file URL"),
            ("? / Esc", "toggle help / cancel a mode"),
        ]
        let columnGap: CGFloat = 28
        let columnWidth = (card.width - 48 - columnGap) / 2
        let top = card.minY + 67
        drawHelpColumn(left, x: card.minX + 24, y: top, width: columnWidth)
        drawHelpColumn(right, x: card.minX + 24 + columnWidth + columnGap,
                       y: top, width: columnWidth)
    }

    private func drawHelpColumn(_ rows: [(String, String)], x: CGFloat,
                                y: CGFloat, width: CGFloat) {
        let keyAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 13, weight: .bold),
            .foregroundColor: NSColor(calibratedRed: 1.0, green: 0.82, blue: 0.25, alpha: 1),
        ]
        let descriptionAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12),
            .foregroundColor: NSColor(calibratedWhite: 0.82, alpha: 1),
        ]
        var rowY = y
        for (keys, description) in rows {
            (keys as NSString).draw(at: .init(x: x, y: rowY), withAttributes: keyAttributes)
            let descriptionRect = NSRect(x: x, y: rowY + 20, width: width, height: 32)
            (description as NSString).draw(in: descriptionRect,
                                           withAttributes: descriptionAttributes)
            rowY += 49
        }
    }
}
