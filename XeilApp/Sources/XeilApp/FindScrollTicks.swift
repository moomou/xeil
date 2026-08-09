import AppKit

/// Firefox-style narrow vertical strip pinned to the right edge of the
/// PDFView. Each match becomes a horizontal tick at its normalized
/// document-space position (0 = top, 1 = bottom). Clicking a tick jumps
/// to that match.
final class FindScrollTicks: NSView {

    /// Normalized 0…1 positions, one per match, in match order.
    var positions: [Double] = [] {
        didSet { needsDisplay = true }
    }

    /// Index of the active match — drawn larger / in a distinct color.
    var currentIndex: Int = -1 {
        didSet { if oldValue != currentIndex { needsDisplay = true } }
    }

    var onTickClicked: ((Int) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }   // top-down y matches `positions`

    /// Colors that survive both Xeil's dark mode (near-black background)
    /// and macOS light mode (off-white background). The strip itself
    /// gets a translucent dark column tint plus a 1px stroked border so
    /// the user can find it without the bar being visible; ticks are
    /// solid bright orange with a thin contrast stroke so they read on
    /// any background.
    override func draw(_ dirtyRect: NSRect) {
        let b = bounds
        let inset: CGFloat = 2
        let tickHeight: CGFloat = 4

        // Column background — slightly darker in light mode, slightly
        // lighter in dark mode, so the strip is visible without the
        // find bar being shown.
        let isDarkSurround = bestEffortDarkBackground()
        let columnBG = isDarkSurround
            ? NSColor(white: 1.0, alpha: 0.10)
            : NSColor(white: 0.0, alpha: 0.10)
        columnBG.setFill()
        NSBezierPath(rect: b).fill()

        // Border on the inner edge so the strip's left edge is clear.
        let edge = isDarkSurround
            ? NSColor(white: 1.0, alpha: 0.20)
            : NSColor(white: 0.0, alpha: 0.20)
        edge.setStroke()
        let edgePath = NSBezierPath()
        edgePath.move(to: NSPoint(x: 0.5, y: 0))
        edgePath.line(to: NSPoint(x: 0.5, y: b.height))
        edgePath.lineWidth = 1
        edgePath.stroke()

        let fillColor = NSColor.systemOrange
        let activeFill = NSColor.systemRed
        let strokeColor = isDarkSurround
            ? NSColor(white: 0.0, alpha: 0.55)
            : NSColor(white: 0.0, alpha: 0.65)

        for (i, p) in positions.enumerated() {
            let clamped = max(0.0, min(1.0, p))
            let y = CGFloat(clamped) * (b.height - tickHeight)
            let active = (i == currentIndex)
            let h: CGFloat = active ? tickHeight + 3 : tickHeight
            let r = NSRect(x: inset, y: y, width: b.width - inset * 2, height: h)
            let path = NSBezierPath(roundedRect: r, xRadius: 1.5, yRadius: 1.5)
            (active ? activeFill : fillColor).setFill()
            path.fill()
            strokeColor.setStroke()
            path.lineWidth = 0.75
            path.stroke()
        }
    }

    /// Sample the underlying window background to decide whether we're
    /// over a dark or light surface. Xeil's dark mode paints the
    /// container near-black, so checking the host window background
    /// color is a cheap proxy.
    private func bestEffortDarkBackground() -> Bool {
        if let bg = window?.backgroundColor?.usingColorSpace(.sRGB) {
            let lum = 0.299 * bg.redComponent
                   + 0.587 * bg.greenComponent
                   + 0.114 * bg.blueComponent
            return lum < 0.5
        }
        return false
    }

    /// Map a click y-coordinate to the nearest tick (within tolerance)
    /// and forward the index.
    override func mouseDown(with event: NSEvent) {
        guard !positions.isEmpty, bounds.height > 0 else { return }
        let pt = convert(event.locationInWindow, from: nil)
        let frac = Double(pt.y / bounds.height)
        var best = -1
        var bestDist = Double.infinity
        for (i, p) in positions.enumerated() {
            let d = abs(p - frac)
            if d < bestDist { bestDist = d; best = i }
        }
        // ~2 % of bar height tolerance — generous enough for cluttered
        // docs, strict enough that random scrollbar clicks don't fire.
        if best >= 0 && bestDist < 0.02 { onTickClicked?(best) }
    }

    /// Make sure mouseDown only fires on the strip's actual area, not
    /// past its frame (the strip overlays the system scroller area on
    /// some macOS versions).
    override func hitTest(_ point: NSPoint) -> NSView? {
        // Only claim clicks if there's a tick close enough — otherwise
        // pass through to the underlying PDFView / scroller.
        guard !positions.isEmpty else { return nil }
        let local = convert(point, from: superview)
        guard bounds.contains(local), bounds.height > 0 else { return nil }
        let frac = Double(local.y / bounds.height)
        for p in positions where abs(p - frac) < 0.02 {
            return self
        }
        return nil
    }
}
