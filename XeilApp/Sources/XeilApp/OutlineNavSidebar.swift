import AppKit
import PDFKit

/// Right-edge sidebar showing the PDF's top-level outline (table of
/// contents) as a column of ticks, with a small dot indicating the
/// current section and a hover tooltip showing each section's title.
///
/// Only the root-level outline entries are surfaced — "major sections" —
/// because deeper levels would clutter the strip.
final class OutlineNavSidebar: NSView {

    struct Entry {
        let title: String
        /// 0-based destination page index for O(1) current-section tracking.
        let pageIndex: Int
        /// PDFKit outline node to navigate to.
        let outline: PDFOutline
    }

    private(set) var entries: [Entry] = []
    private var currentIndex: Int = -1

    /// Index of the tick the mouse is currently over (for tooltip).
    private var hoverIndex: Int = -1

    var isDarkMode: Bool = false {
        didSet { if oldValue != isDarkMode { needsDisplay = true } }
    }

    override var isHidden: Bool {
        didSet {
            if isHidden {
                hoverIndex = -1
                hideTooltip()
            }
        }
    }

    var onSelectEntry: ((PDFOutline) -> Void)?

    // MARK: - Layout constants
    private let dotDiameter: CGFloat = 4
    private let tickLeadingX: CGFloat = 7
    private let tickTrailingInset: CGFloat = 3
    private let tickHeight: CGFloat = 2
    /// Vertical pitch between consecutive ticks. Also the height of each
    /// tick's invisible hit-target band, so clicks are forgiving.
    private let tickPitch: CGFloat = 14
    /// Top/bottom padding inside the strip so ticks don't crowd the edges.
    private let edgePadding: CGFloat = 8

    // MARK: - Tooltip
    private let tooltipLabel = NSTextField(labelWithString: "")
    private let tooltipBG = NSVisualEffectView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        setupTooltip()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    private func setupTooltip() {
        tooltipBG.material = .hudWindow
        tooltipBG.blendingMode = .withinWindow
        tooltipBG.state = .active
        tooltipBG.wantsLayer = true
        tooltipBG.layer?.cornerRadius = 6
        tooltipBG.layer?.masksToBounds = true
        tooltipBG.isHidden = true
        tooltipBG.translatesAutoresizingMaskIntoConstraints = false

        tooltipLabel.font = .systemFont(ofSize: 12, weight: .medium)
        tooltipLabel.textColor = .labelColor
        tooltipLabel.lineBreakMode = .byTruncatingTail
        tooltipLabel.maximumNumberOfLines = 1
        tooltipLabel.translatesAutoresizingMaskIntoConstraints = false
        tooltipBG.addSubview(tooltipLabel)
        NSLayoutConstraint.activate([
            tooltipLabel.leadingAnchor.constraint(equalTo: tooltipBG.leadingAnchor, constant: 10),
            tooltipLabel.trailingAnchor.constraint(equalTo: tooltipBG.trailingAnchor, constant: -10),
            tooltipLabel.topAnchor.constraint(equalTo: tooltipBG.topAnchor, constant: 6),
            tooltipLabel.bottomAnchor.constraint(equalTo: tooltipBG.bottomAnchor, constant: -6),
        ])
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        if let parent = superview, tooltipBG.superview !== parent {
            parent.addSubview(tooltipBG)
        }
    }

    // MARK: - Public API

    func setEntries(_ e: [Entry]) {
        self.entries = e
        self.currentIndex = -1
        hideTooltip()
        needsDisplay = true
    }

    func setCurrentIndex(_ i: Int) {
        if i != currentIndex {
            currentIndex = i
            needsDisplay = true
        }
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard !entries.isEmpty else { return }

        let dark = isDarkMode
        let tickColor = dark
            ? NSColor(white: 1.0, alpha: 0.55)
            : NSColor(white: 0.0, alpha: 0.55)
        let dotColor = NSColor.controlAccentColor
        let tickW = max(2, bounds.width - tickLeadingX - tickTrailingInset)

        for i in 0..<entries.count {
            let cy = tickCenterY(i)
            let r = NSRect(x: tickLeadingX,
                           y: cy - tickHeight / 2,
                           width: tickW,
                           height: tickHeight)
            let active = (i == currentIndex)
            let col = active
                ? (dark ? NSColor.white : NSColor.black)
                : tickColor
            col.setFill()
            NSBezierPath(rect: r).fill()

            if active {
                let d = dotDiameter
                let dr = NSRect(x: 1, y: cy - d / 2, width: d, height: d)
                dotColor.setFill()
                NSBezierPath(ovalIn: dr).fill()
            }
        }
    }

    private func tickAreaRect() -> NSRect {
        let b = bounds
        return NSRect(x: 0, y: edgePadding, width: b.width,
                      height: max(0, b.height - edgePadding * 2))
    }

    /// Y center (in self coords, flipped) of tick `i`. Ticks are laid out
    /// as a compact stack of `tickPitch`-spaced rows, vertically centered
    /// within the strip. If the stack would overflow the available
    /// area, it falls back to evenly distributing within that area.
    private func tickCenterY(_ i: Int) -> CGFloat {
        let usable = tickAreaRect()
        let n = entries.count
        guard n > 0 else { return usable.midY }
        let total = CGFloat(n) * tickPitch
        if total <= usable.height {
            let startY = usable.midY - total / 2 + tickPitch / 2
            return startY + CGFloat(i) * tickPitch
        } else {
            // Too many sections to fit at fixed pitch — distribute evenly.
            let pitch = usable.height / CGFloat(n)
            return usable.minY + pitch / 2 + CGFloat(i) * pitch
        }
    }

    // MARK: - Mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for ta in trackingAreas { removeTrackingArea(ta) }
        let opts: NSTrackingArea.Options = [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow]
        addTrackingArea(NSTrackingArea(rect: bounds, options: opts, owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) {
        updateHover(at: convert(event.locationInWindow, from: nil))
    }
    override func mouseMoved(with event: NSEvent) {
        updateHover(at: convert(event.locationInWindow, from: nil))
    }
    override func mouseExited(with event: NSEvent) {
        hoverIndex = -1
        hideTooltip()
    }

    private func updateHover(at pt: NSPoint) {
        let i = nearestTick(to: pt.y, tolerance: tickPitch / 2)
        if i != hoverIndex {
            hoverIndex = i
            if i >= 0 { showTooltip(forIndex: i) } else { hideTooltip() }
        }
    }

    private func nearestTick(to y: CGFloat, tolerance: CGFloat) -> Int {
        guard !entries.isEmpty else { return -1 }
        var best = -1
        var bestDist: CGFloat = .infinity
        for i in 0..<entries.count {
            let d = abs(tickCenterY(i) - y)
            if d < bestDist { bestDist = d; best = i }
        }
        return bestDist <= tolerance ? best : -1
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let i = nearestTick(to: pt.y, tolerance: tickPitch / 2)
        if i >= 0 {
            onSelectEntry?(entries[i].outline)
        }
    }

    /// Pass-through hit testing: only claim clicks within a tick's hit
    /// band, otherwise let the PDFView/scroller underneath receive them.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        if nearestTick(to: local.y, tolerance: tickPitch / 2) >= 0 { return self }
        return nil
    }

    // MARK: - Tooltip placement

    private func showTooltip(forIndex i: Int) {
        guard i >= 0, i < entries.count, let parent = superview else { return }
        tooltipLabel.stringValue = entries[i].title
        tooltipBG.layoutSubtreeIfNeeded()
        let size = tooltipBG.fittingSize
        let maxW: CGFloat = 360
        let w = min(maxW, size.width)
        let h = size.height
        let tickYInSelf = tickCenterY(i)
        // self.isFlipped == true, but parent (container NSView) is not.
        // Convert via convert(_:to:) so we land in parent's coordinate space.
        let anchorInParent = convert(NSPoint(x: 0, y: tickYInSelf), to: parent)
        let x = anchorInParent.x - w - 8
        let y = anchorInParent.y - h / 2
        let clampedX = max(8, x)
        let clampedY = max(8, min(parent.bounds.height - h - 8, y))
        tooltipBG.frame = NSRect(x: clampedX, y: clampedY, width: w, height: h)
        if tooltipBG.superview !== parent {
            parent.addSubview(tooltipBG, positioned: .above, relativeTo: self)
        }
        tooltipBG.isHidden = false
    }

    private func hideTooltip() {
        tooltipBG.isHidden = true
    }
}
