import AppKit
import PDFKit

/// Draws dark-mode markup independently of PDFKit's cached page tiles.
/// Source annotations stay hidden in dark mode; this click-through overlay
/// repaints immediately when annotations, scale, or scroll position change.
final class AnnotationMarkupOverlayView: NSView {
    private weak var pdfView: PDFView?
    private weak var observedClip: NSClipView?
    var isDarkMode: () -> Bool = { false }

    override var isFlipped: Bool { false }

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
        let center = NotificationCenter.default
        for name in [Notification.Name.PDFViewScaleChanged,
                     .PDFViewPageChanged,
                     .PDFViewDisplayBoxChanged,
                     .PDFViewVisiblePagesChanged] {
            center.addObserver(self, selector: #selector(refresh),
                               name: name, object: pdfView)
        }
        observeScrollViewIfNeeded()
    }

    private func observeScrollViewIfNeeded() {
        if let clip = pdfView?.subviews.compactMap({ $0 as? NSScrollView }).first?.contentView {
            guard observedClip !== clip else { return }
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
    }

    @objc func refresh() {
        observeScrollViewIfNeeded()
        isHidden = !isDarkMode()
        needsDisplay = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard isDarkMode(),
              let pdfView,
              let context = NSGraphicsContext.current?.cgContext else { return }
        let pages = pdfView.visiblePages.isEmpty
            ? [pdfView.currentPage].compactMap { $0 }
            : pdfView.visiblePages

        for page in pages {
            guard let page = page as? XeilPDFPage else { continue }
            let origin = localPoint(CGPoint.zero, from: page, in: pdfView)
            let xUnit = localPoint(CGPoint(x: 1, y: 0), from: page, in: pdfView)
            let yUnit = localPoint(CGPoint(x: 0, y: 1), from: page, in: pdfView)
            let pageToOverlay = CGAffineTransform(
                a: xUnit.x - origin.x,
                b: xUnit.y - origin.y,
                c: yUnit.x - origin.x,
                d: yUnit.y - origin.y,
                tx: origin.x,
                ty: origin.y
            )

            context.saveGState()
            context.concatenate(pageToOverlay)
            page.drawDarkModeAnnotations(to: context)
            context.restoreGState()
        }
    }

    private func localPoint(_ point: CGPoint, from page: PDFPage,
                            in pdfView: PDFView) -> CGPoint {
        convert(pdfView.convert(point, from: page), from: pdfView)
    }
}
