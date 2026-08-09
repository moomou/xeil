#if XEIL_AI_GUIDE
import AppKit
import PDFKit

// MARK: - AI Guided Reading — coordinator
//
// The ONE type core Xeil touches for this feature. It owns the service, the
// highlight overlay, and the side panel, and wires them together. Core Xeil
// (PDFViewController) only: constructs it, calls `toggle()`, tells it when the
// document or appearance changes. Everything else stays in the `AIGuide*`
// module so the feature can't destabilize the reader.

final class AIGuideController {

    private let pdfView: PDFView
    private weak var hostView: NSView?
    private let reserveRightInset: (CGFloat) -> Void
    private let isDarkMode: () -> Bool

    private let service = AIGuideService()
    private lazy var overlay = AIGuideOverlayView(pdfView: pdfView)
    private let panel = AIGuidePanel(frame: .zero)

    private(set) var isActive = false
    private var installed = false

    /// Resolved state for the current document.
    private var analyzedURL: URL?
    private var guide: AIGuide?
    private var selections: [Int: PDFSelection] = [:]
    private var activeIndex = -1
    private var consentedURL: URL?

    init(pdfView: PDFView,
         hostView: NSView,
         reserveRightInset: @escaping (CGFloat) -> Void,
         isDarkMode: @escaping () -> Bool) {
        self.pdfView = pdfView
        self.hostView = hostView
        self.reserveRightInset = reserveRightInset
        self.isDarkMode = isDarkMode
    }
    deinit { NotificationCenter.default.removeObserver(self) }

    // MARK: Core-facing API

    func toggle() {
        isActive ? deactivate() : activate()
    }

    /// A different PDF was loaded — drop all AI state and hide the UI.
    func documentDidChange(url: URL?) {
        if analyzedURL != url { consentedURL = nil }
        guard installed || isActive else {
            analyzedURL = url
            return
        }
        if isActive { deactivate() }
        service.cancel()
        guide = nil
        selections = [:]
        activeIndex = -1
        overlay.clear()
        analyzedURL = url
    }

    func appearanceDidChange() {
        guard installed else { return }
        panel.applyAppearance(dark: isDarkMode())
        overlay.needsDisplay = true
    }

    // MARK: Activation

    private func activate() {
        installIfNeeded()
        isActive = true
        panel.applyAppearance(dark: isDarkMode())
        panel.isHidden = false
        overlay.isHidden = false
        reserveRightInset(AIGuidePanel.preferredWidth)
        startPageSync()

        guard let doc = pdfView.document else {
            panel.showError("Open a PDF first, then start AI Guided Reading.")
            return
        }
        if let guide {
            apply(guide: guide, doc: doc, streaming: false)
        } else if confirmExternalAnalysis() {
            runAnalysis(force: false)
        } else {
            deactivate()
        }
    }

    private func confirmExternalAnalysis() -> Bool {
        guard consentedURL != analyzedURL else { return true }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Send this PDF's text to Copilot?"
        alert.informativeText = """
        AI Guided Reading extracts text from this document and sends it through \
        the external Copilot CLI for analysis. The default Xeil build never \
        transmits document content.
        """
        alert.addButton(withTitle: "Send Extracted Text")
        alert.addButton(withTitle: "Cancel")

        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        consentedURL = analyzedURL
        return true
    }

    private func deactivate() {
        isActive = false
        service.cancel()
        stopPageSync()
        panel.isHidden = true
        overlay.isHidden = true
        reserveRightInset(0)
    }

    private func installIfNeeded() {
        guard !installed, let host = hostView else { return }
        installed = true

        overlay.isDark = { [weak self] in self?.isDarkMode() ?? false }
        // Clicking a highlight in the PDF focuses its card in the panel WITHOUT
        // moving the PDF (the passage is already on screen — the user clicked it).
        overlay.onClickPoint = { [weak self] idx in self?.focus(index: idx, scroll: false) }
        overlay.translatesAutoresizingMaskIntoConstraints = false
        overlay.isHidden = true
        host.addSubview(overlay, positioned: .above, relativeTo: pdfView)

        panel.onSelectPoint = { [weak self] idx in self?.focus(index: idx, scroll: true) }
        panel.onClose = { [weak self] in self?.deactivate() }
        panel.onRetry = { [weak self] in self?.runAnalysis(force: true) }
        panel.isHidden = true
        host.addSubview(panel, positioned: .above, relativeTo: overlay)

        NSLayoutConstraint.activate([
            overlay.topAnchor.constraint(equalTo: pdfView.topAnchor),
            overlay.bottomAnchor.constraint(equalTo: pdfView.bottomAnchor),
            overlay.leadingAnchor.constraint(equalTo: pdfView.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: pdfView.trailingAnchor),

            panel.topAnchor.constraint(equalTo: host.topAnchor),
            panel.bottomAnchor.constraint(equalTo: host.bottomAnchor),
            panel.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            panel.widthAnchor.constraint(equalToConstant: AIGuidePanel.preferredWidth),
        ])
    }

    // MARK: Analysis

    private func runAnalysis(force: Bool) {
        guard let doc = pdfView.document, let url = analyzedURL else {
            panel.showError("Open a PDF first, then start AI Guided Reading.")
            return
        }
        overlay.clear()
        selections = [:]
        activeIndex = -1
        panel.showLoading()

        service.analyze(document: doc, url: url, force: force,
            progress: { [weak self] partial in
                guard let self, self.isActive else { return }
                self.apply(guide: partial, doc: doc, streaming: true)
            },
            completion: { [weak self] result in
                guard let self, self.isActive else { return }
                switch result {
                case .failure(.cancelled):
                    break
                case .failure(let f):
                    self.panel.showError(f.message)
                case .success(let guide):
                    self.apply(guide: guide, doc: doc, streaming: false)
                }
            })
    }

    /// Locate every point's quote, rebuild the highlight overlay and the panel.
    /// `streaming` keeps a "analyzing more…" hint visible while later chunks are
    /// still arriving.
    private func apply(guide: AIGuide, doc: PDFDocument, streaming: Bool) {
        self.guide = guide
        selections = [:]
        var items: [AIGuideOverlayView.Item] = []

        for (i, point) in guide.points.enumerated() {
            guard let sel = AIGuideService.locate(quote: point.quote, page1Based: point.page, in: doc)
            else { continue }
            selections[i] = sel
            let importance = AIGuide.Importance(raw: point.importance)
            var byPage: [PDFPage: [CGRect]] = [:]
            for line in sel.selectionsByLine() {
                guard let pg = line.pages.first else { continue }
                byPage[pg, default: []].append(line.bounds(for: pg))
            }
            for (pg, rects) in byPage {
                items.append(.init(index: i, page: pg, rects: rects, importance: importance))
            }
        }

        overlay.setItems(items)
        panel.show(guide: guide,
                   hasHighlight: { [weak self] in self?.selections[$0] != nil },
                   streaming: streaming)
        syncActiveToVisiblePage()
    }

    // MARK: Focus + scroll sync

    private func focus(index: Int, scroll: Bool) {
        activeIndex = index
        overlay.setActive(index)
        panel.setActivePoint(index)
        if scroll, let sel = selections[index] {
            pdfView.go(to: sel)
        }
    }

    private func startPageSync() {
        NotificationCenter.default.addObserver(
            self, selector: #selector(pageChanged),
            name: .PDFViewPageChanged, object: pdfView)
    }

    private func stopPageSync() {
        NotificationCenter.default.removeObserver(self, name: .PDFViewPageChanged, object: pdfView)
    }

    @objc private func pageChanged() { syncActiveToVisiblePage() }

    /// Highlight (in the panel + overlay) the first guide point whose quote
    /// lives on the currently-visible page, without moving the PDF. Used for
    /// manual scrolling; it must NOT override an explicit click, so if the
    /// already-active point is on this page it is kept as-is.
    private func syncActiveToVisiblePage() {
        guard let doc = pdfView.document, let page = pdfView.currentPage else { return }
        let pageIdx = doc.index(for: page)
        // Keep the current selection if its passage is on the visible page.
        if activeIndex >= 0, let p = selections[activeIndex]?.pages.first,
           doc.index(for: p) == pageIdx { return }
        // Otherwise adopt the lowest point index (reading order) on this page.
        let match = selections.keys.sorted().first { key in
            guard let p = selections[key]?.pages.first else { return false }
            return doc.index(for: p) == pageIdx
        }
        guard let idx = match, idx != activeIndex else { return }
        activeIndex = idx
        overlay.setActive(idx)
        panel.setActivePoint(idx)
    }
}
#endif
