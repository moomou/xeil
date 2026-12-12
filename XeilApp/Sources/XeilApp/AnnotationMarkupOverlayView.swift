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

    @objc func refresh() {
        observeScrollViewIfNeeded()
        guard isDarkMode() else {
            if !isHidden { isHidden = true }
            return
        }
        let hasMarkup = visiblePages().contains { ($0 as? XeilPDFPage)?.hasDarkModeMarkup == true }
        isHidden = !hasMarkup
        if hasMarkup {
            needsDisplay = true
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func visiblePages() -> [PDFPage] {
        guard let pdfView else { return [] }
        let visible = pdfView.visiblePages
        if !visible.isEmpty { return visible }
        return pdfView.currentPage.map { [$0] } ?? []
    }

    override func draw(_ dirtyRect: NSRect) {
        guard isDarkMode(),
              let pdfView,
              let context = NSGraphicsContext.current?.cgContext else { return }

        let displayBox = pdfView.displayBox
        for page in visiblePages() {
            guard let page = page as? XeilPDFPage, page.hasDarkModeMarkup else { continue }
            let pageBounds = page.bounds(for: displayBox)
            let pageRectInOverlay = convert(pdfView.convert(pageBounds, from: page), from: pdfView)
            let clippedOverlay = pageRectInOverlay.intersection(dirtyRect)
            if clippedOverlay.isNull || clippedOverlay.isEmpty { continue }

            // Sample a 1000-pt basis span to avoid amplifying small rounding
            // errors across large pages or rotated/cropped coordinate spaces.
            let span: CGFloat = 1000
            let origin = localPoint(CGPoint.zero, from: page, in: pdfView)
            let xSpan = localPoint(CGPoint(x: span, y: 0), from: page, in: pdfView)
            let ySpan = localPoint(CGPoint(x: 0, y: span), from: page, in: pdfView)
            let pageToOverlay = CGAffineTransform(
                a: (xSpan.x - origin.x) / span,
                b: (xSpan.y - origin.y) / span,
                c: (ySpan.x - origin.x) / span,
                d: (ySpan.y - origin.y) / span,
                tx: origin.x,
                ty: origin.y
            )
            let visiblePageRect = pdfView.convert(convert(clippedOverlay, to: pdfView), to: page)

            context.saveGState()
            context.clip(to: pageRectInOverlay)
            context.concatenate(pageToOverlay)
            page.drawDarkModeAnnotations(to: context, visiblePageRect: visiblePageRect)
            context.restoreGState()
        }
    }

    private func localPoint(_ point: CGPoint, from page: PDFPage,
                            in pdfView: PDFView) -> CGPoint {
        convert(pdfView.convert(point, from: page), from: pdfView)
    }
}
