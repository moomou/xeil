#if XEIL_AI_GUIDE
import AppKit
import PDFKit

// MARK: - AI Guided Reading — highlight overlay
//
// A transparent view laid exactly over the PDFView that paints the guide's
// highlight boxes. It uses a CUSTOM overlay (not PDFAnnotations) on purpose:
// AI highlights stay ephemeral and never touch the annotation store, export,
// or undo — keeping the feature decoupled from core Xeil.

final class AIGuideOverlayView: NSView {

    /// One guide point resolved to page-space line rectangles.
    struct Item {
        let index: Int
        let page: PDFPage
        let rects: [CGRect]           // page space
        let importance: AIGuide.Importance
    }
    weak var pdfView: PDFView?
    private weak var observedClip: NSClipView?
    var isDark: () -> Bool = { false }
    var onClickPoint: ((Int) -> Void)?

    private var items: [Item] = []
    private(set) var activeIndex: Int = -1

    override var isFlipped: Bool { false }

    // MARK: Setup

    init(pdfView: PDFView) {
        self.pdfView = pdfView
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        observe()
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit { NotificationCenter.default.removeObserver(self) }

    private func observe() {
        let nc = NotificationCenter.default
        for name in [Notification.Name.PDFViewScaleChanged,
                     .PDFViewPageChanged,
                     .PDFViewDisplayBoxChanged,
                     .PDFViewVisiblePagesChanged] {
            nc.addObserver(self, selector: #selector(refresh), name: name, object: pdfView)
        }
        observeScrollViewIfNeeded()
    }

    private func observeScrollViewIfNeeded() {
        if let observedClip, observedClip.window != nil { return }
        guard let clip = (pdfView?.subviews.first { $0 is NSScrollView } as? NSScrollView)?.contentView else {
            return
        }
        if let observedClip {
            NotificationCenter.default.removeObserver(
                self, name: NSView.boundsDidChangeNotification, object: observedClip)
        }
        observedClip = clip
        clip.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(refresh),
            name: NSView.boundsDidChangeNotification, object: clip)
    }

    @objc private func refresh() {
        observeScrollViewIfNeeded()
        if !items.isEmpty { needsDisplay = true }
    }

    // MARK: Data

    func setItems(_ items: [Item]) {
        self.items = items
        needsDisplay = true
    }

    func setActive(_ index: Int) {
        guard index != activeIndex else { return }
        activeIndex = index
        needsDisplay = true
    }

    func clear() {
        items = []
        activeIndex = -1
        needsDisplay = true
    }

    // MARK: Drawing

    private func visiblePageSet(in pdfView: PDFView) -> Set<ObjectIdentifier> {
        let pages = pdfView.visiblePages
        if !pages.isEmpty {
            return Set(pages.map(ObjectIdentifier.init))
        }
        if let current = pdfView.currentPage {
            return [ObjectIdentifier(current)]
        }
        return []
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let pdfView, !items.isEmpty else { return }
        let visible = visiblePageSet(in: pdfView)
        guard !visible.isEmpty else { return }
        let dark = isDark()
        for item in items where visible.contains(ObjectIdentifier(item.page)) {
            let active = item.index == activeIndex
            let (fill, stroke) = colors(for: item.importance, active: active, dark: dark)
            for pageRect in item.rects {
                let inView = pdfView.convert(pageRect, from: item.page)
                var r = convert(inView, from: pdfView)
                if !r.intersects(dirtyRect) { continue }
                r = r.insetBy(dx: -2, dy: -1)
                let path = NSBezierPath(roundedRect: r, xRadius: 3, yRadius: 3)
                fill.setFill()
                path.fill()
                if active {
                    stroke.setStroke()
                    path.lineWidth = 1.5
                    path.stroke()
                }
            }
        }
    }

    private func colors(for importance: AIGuide.Importance, active: Bool, dark: Bool) -> (NSColor, NSColor) {
        let base: NSColor
        switch importance {
        case .key:       base = NSColor.systemOrange
        case .important: base = NSColor.systemYellow
        case .note:      base = NSColor.systemTeal
        }
        let fillAlpha: CGFloat
        if dark {
            fillAlpha = active ? 0.46 : 0.28
        } else {
            fillAlpha = active ? 0.42 : 0.22
        }
        return (base.withAlphaComponent(fillAlpha), base.withAlphaComponent(0.95))
    }

    // MARK: Hit testing (click-through except on boxes)

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard boxIndex(atSuperviewPoint: point) != nil else { return nil }
        return self
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if let idx = boxIndex(atLocalPoint: p) {
            onClickPoint?(idx)
        }
    }

    private func boxIndex(atSuperviewPoint point: NSPoint) -> Int? {
        boxIndex(atLocalPoint: convert(point, from: superview))
    }

    /// Topmost (last-drawn) item whose highlight contains `local`.
    private func boxIndex(atLocalPoint local: NSPoint) -> Int? {
        guard let pdfView, !items.isEmpty else { return nil }
        let visible = visiblePageSet(in: pdfView)
        guard !visible.isEmpty else { return nil }
        for item in items.reversed() where visible.contains(ObjectIdentifier(item.page)) {
            for pageRect in item.rects {
                let inView = pdfView.convert(pageRect, from: item.page)
                let r = convert(inView, from: pdfView).insetBy(dx: -2, dy: -1)
                if r.contains(local) { return item.index }
            }
        }
        return nil
    }
}
#endif
