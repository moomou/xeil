import AppKit
import PDFKit
import Quartz
import UniformTypeIdentifiers

/// Native PDF reader window using PDFKit. Smooth zoom, GPU-composited
/// dark mode that preserves images, native selection/search/annotations.
final class PDFViewController: NSViewController {

    private let pdfView = XeilPDFView()
    private lazy var annotationOverlay = AnnotationMarkupOverlayView(pdfView: pdfView)
    private let docDelegate = XeilPDFDocumentDelegate()
    private let store = AnnotationStore()
    private(set) var currentURL: URL?
    private let annotationToolbar = AnnotationToolbar(frame: .zero)
    private var toolbarLeading: NSLayoutConstraint!
    private var toolbarTop: NSLayoutConstraint!
    private let annotationUndo = UndoManager()

    /// Provide our annotation undo manager to the responder chain so that
    /// the standard Edit ▸ Undo / Redo menu items (and ⌘Z / ⇧⌘Z) work
    /// against annotation add/remove operations.
    override var undoManager: UndoManager? { annotationUndo }
    private var toolbarVisible: Bool = UserDefaults.standard.object(forKey: "xeil.toolbarVisible") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(toolbarVisible, forKey: "xeil.toolbarVisible")
            applyToolbarVisibility(animated: true)
        }
    }
    /// Currently armed annotation tool. nil = no tool (selection acts
    /// normally). When set, a finished text selection auto-applies the
    /// corresponding annotation and the tool stays armed for the next
    /// selection (Skim-style sticky tool mode).
    enum AnnotationToolKind { case highlight, underline, strikeOut, note, eraser }
    private var activeTool: AnnotationToolKind? {
        didSet {
            annotationToolbar.activeToolKey = toolbarKey(for: activeTool)
            updateEraserMonitor()
        }
    }
    private var selectionDebounce: DispatchWorkItem?
    private var eraserMonitor: Any?
    private var batchingPersistence = false
    private var cachedTickLayout: (docID: ObjectIdentifier, box: PDFDisplayBox, offsets: [Double], total: Double)?

    // MARK: - Vim navigation state
    private var vimKeys = VimKeyInterpreter()
    private var vimSequenceTimer: DispatchWorkItem?
    private var vimScrollTarget: NSPoint?
    private let vimOverlay = VimModeOverlay(frame: .zero)
    private var vimHelpVisible = false
    private var vimHintPrefix = ""
    private struct VimLinkTarget {
        let label: String
        let annotation: PDFAnnotation
        let rect: NSRect
    }
    private var vimLinkTargets: [VimLinkTarget] = []

    // MARK: - Find bar state
    private let findBar = FindBar(frame: .zero)
    private var findBarTop: NSLayoutConstraint!
    private var findMatches: [PDFSelection] = []
    private var findIndex: Int = -1
    private var findDebounce: DispatchWorkItem?
    private var findBarVisible = false
    private var vimFindEntry = false
    private let scrollTicks = FindScrollTicks(frame: .zero)
    private let outlineNav = OutlineNavSidebar(frame: .zero)
    private var findTicksTrailing: NSLayoutConstraint!

    /// pdfView's trailing constraint, stored so the AI Guided Reading panel
    /// can reserve room on the right via `reserveRightInset(_:)`.
    private var pdfTrailing: NSLayoutConstraint!
    /// True while the AI panel occupies the right rail; suppresses the outline
    /// nav / find-tick strips so they don't float over the page.
    private var rightRailReserved = false
    /// AI Guided Reading feature. Created lazily on first use so it adds zero
    /// cost (and zero surface area) until the user opts in. See AIGuide*.swift.
#if XEIL_AI_GUIDE
    private var aiGuide: AIGuideController?
#endif

    private func toolbarKey(for tool: AnnotationToolKind?) -> String? {
        switch tool {
        case .highlight: return "highlighter"
        case .underline: return "underline"
        case .strikeOut: return "strikethrough"
        case .note: return "note.text"
        case .eraser: return "eraser"
        case .none: return nil
        }
    }
    private var darkMode: Bool = UserDefaults.standard.bool(forKey: "xeil.darkMode") {
        didSet {
            XeilPDFPage.darkMode = darkMode
            XeilPDFPage.setDarkMode(darkMode, for: pdfView.document)
            UserDefaults.standard.set(darkMode, forKey: "xeil.darkMode")
            applyBackgroundColor()
            configureAnnotationRendering(in: pdfView.document)
            forcePDFRerender()
            annotationOverlay.refresh()
#if XEIL_AI_GUIDE
            aiGuide?.appearanceDidChange()
#endif
        }
    }

    private var primaryScrollView: NSScrollView? {
        if let direct = pdfView.subviews.first(where: { $0 is NSScrollView }) as? NSScrollView {
            return direct
        }
        return interiorScrollViews().first
    }

    /// PDFView keeps its own internal tile cache and ignores
    /// `needsDisplay`/`layoutDocumentView` for tiles that are already
    /// rasterized. The reliable way to force a full re-render is to
    /// detach and re-attach the document. Preserve scroll position,
    /// auto-scaling, selection, and find highlights across the reload.
    private func forcePDFRerender() {
        guard let doc = pdfView.document else { return }
        let scrollPoint = primaryScrollView?.contentView.bounds.origin
        let currentPage = pdfView.currentPage
        let wasAutoScaling = pdfView.autoScales
        let scale = pdfView.scaleFactor
        let savedSelection = pdfView.currentSelection
        let savedHighlights = pdfView.highlightedSelections

        pdfView.document = nil
        pdfView.document = doc
        if wasAutoScaling {
            pdfView.autoScales = true
        } else {
            pdfView.scaleFactor = scale
        }
        if let pt = scrollPoint, let scroll = primaryScrollView {
            scroll.contentView.scroll(to: pt)
            scroll.reflectScrolledClipView(scroll.contentView)
        } else if let p = currentPage {
            pdfView.go(to: p)
        }
        pdfView.highlightedSelections = savedHighlights
        if let savedSelection {
            pdfView.setCurrentSelection(savedSelection, animate: false)
        }
        applyBackgroundColor()
    }

    private func interiorScrollViews() -> [NSScrollView] {
        var result: [NSScrollView] = []
        func walk(_ v: NSView) {
            if let s = v as? NSScrollView { result.append(s) }
            for sub in v.subviews { walk(sub) }
        }
        walk(pdfView)
        return result
    }

    private func applyBackgroundColor() {
        let bg = backgroundColor()
        // The PDF page renders as pure (0,0,0) after dark-mode inversion,
        // but `bg` = rgb(30). That contrast paints a visible darker column
        // in the 16pt scroller area on the right (the scroller column has
        // no page content over it). Use pure black for every PDF surface
        // in dark mode so the scroller area blends with the inverted page.
        let scrollSurface = darkMode ? NSColor.black : bg
        view.window?.appearance = NSAppearance(named: darkMode ? .darkAqua : .aqua)
        view.window?.backgroundColor = bg
        view.layer?.backgroundColor = bg.cgColor
        pdfView.backgroundColor = scrollSurface
        // PDFView's interior NSScrollView and its content/document views
        // have their own background that briefly shows during tile
        // rasterization — without darkening them, every new page that
        // scrolls in flashes a light grey rectangle before our render
        // lands.
        let scrolls = interiorScrollViews()
        for scroll in scrolls {
            scroll.wantsLayer = true
            scroll.layer?.backgroundColor = scrollSurface.cgColor
            scroll.contentView.wantsLayer = true
            scroll.contentView.layer?.backgroundColor = scrollSurface.cgColor
            scroll.drawsBackground = true
            scroll.backgroundColor = scrollSurface
            scroll.contentView.drawsBackground = true
            scroll.contentView.backgroundColor = scrollSurface
            // Modern macOS NSScrollView paints its background via an
            // internal _NSScrollViewContentBackgroundView. Force its
            // layer color too.
            for sub in scroll.subviews where String(describing: type(of: sub)).contains("BackgroundView") {
                sub.wantsLayer = true
                sub.layer?.backgroundColor = scrollSurface.cgColor
            }
            // Use the native macOS overlay scroller (Preview-style:
            // invisible at rest, fades in during scroll). When pure-black
            // surface is set above, the scroller's gutter area blends
            // with the inverted-dark PDF page so no visible "column"
            // remains when idle.
            scroll.hasVerticalScroller = true
            scroll.hasHorizontalScroller = false
            scroll.scrollerStyle = .overlay
            scroll.autohidesScrollers = true
            scroll.verticalScroller?.scrollerStyle = .overlay
            scroll.verticalScroller?.knobStyle = darkMode ? .light : .default
            if let doc = scroll.documentView {
                doc.wantsLayer = true
                doc.layer?.backgroundColor = bg.cgColor
            }
        }
        // Keep right-rail strips synced with the active dark/light surface.
        scrollTicks.isDarkMode = darkMode
        outlineNav.isDarkMode = darkMode
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        applyBackgroundColor()
    }

    override func loadView() {
        let container = NSView()
        container.wantsLayer = true
        view = container

        XeilPDFPage.darkMode = darkMode

        pdfView.translatesAutoresizingMaskIntoConstraints = false
        pdfView.autoScales = true
        pdfView.displayMode = .singlePageContinuous
        pdfView.displayDirection = .vertical
        pdfView.backgroundColor = backgroundColor()
        container.addSubview(pdfView)

        pdfTrailing = pdfView.trailingAnchor.constraint(equalTo: container.trailingAnchor)
        NSLayoutConstraint.activate([
            pdfView.topAnchor.constraint(equalTo: container.topAnchor),
            pdfView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            pdfView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            pdfTrailing,
        ])

        annotationOverlay.isDarkMode = { [weak self] in self?.darkMode ?? false }
        container.addSubview(annotationOverlay, positioned: .above, relativeTo: pdfView)
        NSLayoutConstraint.activate([
            annotationOverlay.topAnchor.constraint(equalTo: pdfView.topAnchor),
            annotationOverlay.bottomAnchor.constraint(equalTo: pdfView.bottomAnchor),
            annotationOverlay.leadingAnchor.constraint(equalTo: pdfView.leadingAnchor),
            annotationOverlay.trailingAnchor.constraint(equalTo: pdfView.trailingAnchor),
        ])
        annotationOverlay.refresh()

        annotationToolbar.translatesAutoresizingMaskIntoConstraints = false
        annotationToolbar.actionTarget = self
        container.addSubview(annotationToolbar)
        // Leading/top constraints with mutable constants so the toolbar
        // can be dragged. Constants are set the first time the view is
        // laid out (we need real container.bounds to compute the
        // top-centered default), in viewDidLayout below.
        toolbarLeading = annotationToolbar.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 0)
        toolbarTop = annotationToolbar.topAnchor.constraint(equalTo: container.topAnchor, constant: 16)
        NSLayoutConstraint.activate([toolbarLeading, toolbarTop])

        annotationToolbar.onDrag = { [weak self] delta in
            self?.moveToolbar(byDx: delta.x, dy: delta.y)
        }
        annotationToolbar.onDragEnd = { [weak self] in
            self?.persistToolbarPosition()
        }
        annotationToolbar.onResetPosition = { [weak self] in
            self?.resetToolbarPosition()
        }

        applyToolbarVisibility(animated: false)

        // Find bar — pinned top-center, hidden off-screen above the
        // view until ⌘F shows it. Below the annotation toolbar in z
        // order so the toolbar still wins click priority where they
        // overlap (they shouldn't, but defense in depth).
        findBar.translatesAutoresizingMaskIntoConstraints = false
        // Above the annotation toolbar so it doesn't get covered when both
        // are top-anchored. They share roughly the same y-band; the find
        // bar simply wins z-order while it's visible.
        container.addSubview(findBar, positioned: .above, relativeTo: annotationToolbar)
        findBarTop = findBar.topAnchor.constraint(equalTo: container.topAnchor, constant: -60)
        NSLayoutConstraint.activate([
            findBarTop,
            findBar.centerXAnchor.constraint(equalTo: container.centerXAnchor),
        ])
        findBar.isHidden = true
        findBar.onQueryChanged = { [weak self] _ in self?.scheduleFind() }
        findBar.onOptionsChanged = { [weak self] in self?.runFind() }
        findBar.onNext = { [weak self] in self?.advanceFind(by: +1) }
        findBar.onPrevious = { [weak self] in self?.advanceFind(by: -1) }
        findBar.onClose = { [weak self] in self?.closeFindBar() }
        findBar.onSubmit = { [weak self] backwards in
            self?.submitFind(backwards: backwards)
        }

        // Scrollbar ticks strip (Firefox-style) along the right edge of
        // the PDFView. Hidden until matches exist. When the outline nav
        // sidebar is showing, this strip slides inboard by `outlineNavWidth`
        // so the two don't overlap.
        container.addSubview(scrollTicks, positioned: .above, relativeTo: pdfView)
        findTicksTrailing = scrollTicks.trailingAnchor.constraint(equalTo: pdfView.trailingAnchor)
        NSLayoutConstraint.activate([
            scrollTicks.topAnchor.constraint(equalTo: pdfView.topAnchor),
            scrollTicks.bottomAnchor.constraint(equalTo: pdfView.bottomAnchor),
            findTicksTrailing,
            scrollTicks.widthAnchor.constraint(equalToConstant: 12),
        ])
        scrollTicks.isHidden = true
        scrollTicks.onTickClicked = { [weak self] idx in
            guard let self = self else { return }
            self.findIndex = idx
            self.showMatch(at: idx)
        }

        // Outline (table-of-contents) sidebar. Pinned LEFT of the system
        // overlay scroller (~16pt gutter) so they don't overlap when the
        // scroller flashes in during scroll.
        container.addSubview(outlineNav, positioned: .above, relativeTo: pdfView)
        let scrollerGutter: CGFloat = 16
        NSLayoutConstraint.activate([
            outlineNav.topAnchor.constraint(equalTo: pdfView.topAnchor),
            outlineNav.bottomAnchor.constraint(equalTo: pdfView.bottomAnchor),
            outlineNav.trailingAnchor.constraint(equalTo: pdfView.trailingAnchor, constant: -scrollerGutter),
            outlineNav.widthAnchor.constraint(equalToConstant: 20),
        ])
        outlineNav.isHidden = true
        outlineNav.onSelectEntry = { [weak self] entry in
            self?.goToOutline(entry)
        }

        // Vim overlays never accept mouse events or first-responder status.
        // Keeping one full-window surface avoids coordinate mismatches when
        // the PDF view is inset for the AI guide panel.
        container.addSubview(vimOverlay)
        NSLayoutConstraint.activate([
            vimOverlay.topAnchor.constraint(equalTo: container.topAnchor),
            vimOverlay.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            vimOverlay.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            vimOverlay.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        ])

        // Wire the PDFView subclass to vim handlers on this controller.
        pdfView.onVimKey = { [weak self] key in
            guard let self = self else { return false }
            return self.handleVimKey(key)
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        if let m = eraserMonitor {
            NSEvent.removeMonitor(m)
            NSCursor.pop()
        }
    }

    // MARK: - Vimium-style keyboard navigation

    func handleVimKey(_ key: String) -> Bool {
        if vimHelpVisible {
            if key == VimKeyInterpreter.escapeKey || key == "?" {
                vimHelpVisible = false
                vimOverlay.setHelpVisible(false)
            }
            return true
        }
        if !vimLinkTargets.isEmpty {
            return handleVimHintKey(key)
        }

        switch vimKeys.feed(key) {
        case .pending(let queue):
            vimOverlay.showCommandQueue(queue)
            scheduleVimSequenceTimeout()
            return true
        case .command(let command, let count):
            clearVimSequenceFeedback()
            runVimCommand(command, count: count)
            return true
        case .ignored:
            clearVimSequenceFeedback()
            return false
        }
    }

    private func runVimCommand(_ command: VimCommand, count: Int) {
        switch command {
        case .scrollLeft:
            scrollPDF(dx: -60 * CGFloat(count), dy: 0)
        case .scrollDown:
            scrollPDF(dx: 0, dy: 60 * CGFloat(count))
        case .scrollUp:
            scrollPDF(dx: 0, dy: -60 * CGFloat(count))
        case .scrollRight:
            scrollPDF(dx: 60 * CGFloat(count), dy: 0)
        case .scrollHalfPageDown:
            scrollPDFByViewports(0.5 * CGFloat(count))
        case .scrollHalfPageUp:
            scrollPDFByViewports(-0.5 * CGFloat(count))
        case .scrollFullPageDown:
            scrollPDFByViewports(CGFloat(count), overlap: 40)
        case .scrollFullPageUp:
            scrollPDFByViewports(-CGFloat(count), overlap: 40)
        case .scrollToTop:
            vimScrollTarget = nil
            if let firstPage = pdfView.document?.page(at: 0) {
                pdfView.go(to: firstPage)
            }
        case .scrollToBottom:
            vimScrollTarget = nil
            if let document = pdfView.document,
               document.pageCount > 0,
               let lastPage = document.page(at: document.pageCount - 1) {
                pdfView.go(to: lastPage)
            }
        case .scrollToLeft:
            scrollPDFToHorizontalEdge(right: false)
        case .scrollToRight:
            scrollPDFToHorizontalEdge(right: true)
        case .previousPage:
            navigatePDFPages(by: -count)
        case .nextPage:
            navigatePDFPages(by: count)
        case .historyBack:
            for _ in 0..<count {
                guard pdfView.canGoBack else { break }
                pdfView.goBack(nil)
            }
        case .historyForward:
            for _ in 0..<count {
                guard pdfView.canGoForward else { break }
                pdfView.goForward(nil)
            }
        case .previousWindow:
            cycleDocumentWindow(by: -count)
        case .nextWindow:
            cycleDocumentWindow(by: count)
        case .showFind:
            showVimFind()
        case .findNext:
            advanceFind(by: count)
            focusPDFForVimNavigation()
        case .findPrevious:
            advanceFind(by: -count)
            focusPDFForVimNavigation()
        case .showLinkHints:
            beginVimLinkHints()
        case .reloadDocument:
            refreshCurrentPDF()
        case .openDocument:
            openDocument()
        case .copyDocumentURL:
            copyCurrentDocumentURL()
        case .showHelp:
            vimHelpVisible = true
            vimOverlay.setHelpVisible(true)
        case .cancel:
            if findBarVisible {
                closeFindBar()
            } else {
                pdfView.clearSelection()
            }
        }
    }

    private func scheduleVimSequenceTimeout() {
        vimSequenceTimer?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.vimKeys.reset()
            self?.clearVimSequenceFeedback()
        }
        vimSequenceTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }

    private func clearVimSequenceFeedback() {
        vimSequenceTimer?.cancel()
        vimSequenceTimer = nil
        vimOverlay.clearCommandQueue()
    }

    private func scrollPDF(dx: CGFloat, dy: CGFloat) {
        guard let scroll = primaryScrollView else { return }
        let clip = scroll.contentView
        var target = vimScrollTarget ?? clip.bounds.origin
        target.x += dx
        target.y += clip.isFlipped ? dy : -dy
        if let doc = scroll.documentView {
            let maxX = max(0, doc.frame.width - clip.bounds.width)
            let maxY = max(0, doc.frame.height - clip.bounds.height)
            target.x = max(0, min(maxX, target.x))
            target.y = max(0, min(maxY, target.y))
        }
        animatePDFScroll(to: target, in: scroll)
    }

    private func scrollPDFByViewports(_ amount: CGFloat, overlap: CGFloat = 0) {
        guard let scroll = primaryScrollView else { return }
        let direction: CGFloat = amount < 0 ? -1 : 1
        let distance = max(1, scroll.contentView.bounds.height * abs(amount) - overlap)
        scrollPDF(dx: 0, dy: direction * distance)
    }

    private func scrollPDFToHorizontalEdge(right: Bool) {
        guard let scroll = primaryScrollView,
              let documentView = scroll.documentView else { return }
        var target = vimScrollTarget ?? scroll.contentView.bounds.origin
        let maxX = max(0, documentView.frame.width - scroll.contentView.bounds.width)
        target.x = right ? maxX : 0
        animatePDFScroll(to: target, in: scroll)
    }

    private func animatePDFScroll(to target: NSPoint, in scroll: NSScrollView,
                                  animated: Bool = true) {
        let clip = scroll.contentView
        guard target != clip.bounds.origin else { return }
        if !animated {
            vimScrollTarget = nil
            clip.scroll(to: target)
            scroll.reflectScrolledClipView(clip)
            return
        }
        vimScrollTarget = target
        let distance = hypot(target.x - clip.bounds.origin.x, target.y - clip.bounds.origin.y)
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = min(0.2, max(0.08, Double(distance / 2500)))
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            clip.animator().setBoundsOrigin(target)
        }, completionHandler: { [weak self] in
            if self?.vimScrollTarget == target {
                self?.vimScrollTarget = nil
            }
            scroll.reflectScrolledClipView(clip)
        })
    }

    private func navigatePDFPages(by offset: Int) {
        vimScrollTarget = nil
        if offset < 0 {
            for _ in 0..<abs(offset) {
                guard pdfView.canGoToPreviousPage else { break }
                pdfView.goToPreviousPage(nil)
            }
        } else {
            for _ in 0..<offset {
                guard pdfView.canGoToNextPage else { break }
                pdfView.goToNextPage(nil)
            }
        }
    }

    private func cycleDocumentWindow(by offset: Int) {
        (NSApp.delegate as? AppDelegate)?.cycleDocumentWindow(
            from: view.window, by: offset)
    }

    private func beginVimLinkHints() {
        guard let document = pdfView.document else { return }
        struct Candidate {
            let pageIndex: Int
            let annotation: PDFAnnotation
            let rect: NSRect
        }
        var candidates: [Candidate] = []
        let pages = pdfView.visiblePages.isEmpty
            ? [pdfView.currentPage].compactMap { $0 }
            : pdfView.visiblePages
        for page in pages {
            for annotation in page.annotations {
                guard XeilAnnotationKind.normalizedType(of: annotation) == "Link" else { continue }
                let pdfRect = pdfView.convert(annotation.bounds, from: page)
                guard !pdfRect.isEmpty, pdfRect.intersects(pdfView.bounds) else { continue }
                candidates.append(Candidate(
                    pageIndex: document.index(for: page),
                    annotation: annotation,
                    rect: vimOverlay.convert(pdfRect, from: pdfView)))
            }
        }
        candidates.sort {
            if $0.rect.minY != $1.rect.minY { return $0.rect.minY < $1.rect.minY }
            if $0.rect.minX != $1.rect.minX { return $0.rect.minX < $1.rect.minX }
            return $0.pageIndex < $1.pageIndex
        }

        let labels = VimLinkHintLabels.make(count: candidates.count)
        guard !labels.isEmpty else {
            vimOverlay.showMessage("No visible links")
            return
        }
        vimHintPrefix = ""
        vimLinkTargets = zip(labels, candidates).map { label, candidate in
            VimLinkTarget(label: label, annotation: candidate.annotation,
                          rect: candidate.rect)
        }
        vimOverlay.showHints(vimLinkTargets.map {
            VimLinkHintPresentation(label: $0.label, rect: $0.rect)
        })
    }

    private func handleVimHintKey(_ key: String) -> Bool {
        if key == VimKeyInterpreter.escapeKey {
            endVimLinkHints()
            return true
        }
        if key == VimKeyInterpreter.backspaceKey {
            if !vimHintPrefix.isEmpty { vimHintPrefix.removeLast() }
            vimOverlay.updateHintPrefix(vimHintPrefix)
            return true
        }

        let candidate = vimHintPrefix + key.lowercased()
        let matches = vimLinkTargets.filter { $0.label.hasPrefix(candidate) }
        guard !matches.isEmpty else { return true }
        vimHintPrefix = candidate
        vimOverlay.updateHintPrefix(candidate)
        if matches.count == 1, matches[0].label == candidate {
            let target = matches[0]
            endVimLinkHints()
            followVimLink(target)
        }
        return true
    }

    private func endVimLinkHints() {
        vimLinkTargets = []
        vimHintPrefix = ""
        vimOverlay.hideHints()
    }

    private func followVimLink(_ target: VimLinkTarget) {
        if let action = target.annotation.action {
            pdfView.perform(action)
        } else if let destination = target.annotation.destination {
            pdfView.go(to: destination)
        }
    }

    private func refreshCurrentPDF() {
        guard pdfView.document != nil else { return }
        vimScrollTarget = nil
        forcePDFRerender()
        vimOverlay.showMessage("Refreshed PDF")
    }

    private func copyCurrentDocumentURL() {
        guard let url = currentURL else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
        vimOverlay.showMessage("Copied file URL")
    }

    private var didPlaceToolbar = false
    override func viewDidLayout() {
        super.viewDidLayout()
        if !didPlaceToolbar {
            placeToolbarInitial()
            didPlaceToolbar = true
        } else {
            // Re-clamp on window resize so the toolbar doesn't drift
            // outside the visible area.
            clampToolbar()
        }
    }

    private func placeToolbarInitial() {
        annotationToolbar.layoutSubtreeIfNeeded()
        let size = annotationToolbar.fittingSize
        let cw = view.bounds.width
        if let savedX = UserDefaults.standard.object(forKey: "xeil.toolbarX") as? Double,
           let savedY = UserDefaults.standard.object(forKey: "xeil.toolbarY") as? Double {
            toolbarLeading.constant = CGFloat(savedX)
            toolbarTop.constant = CGFloat(savedY)
            clampToolbar()
        } else {
            toolbarLeading.constant = max(8, (cw - size.width) / 2)
            toolbarTop.constant = 16
        }
    }

    private func moveToolbar(byDx dx: CGFloat, dy: CGFloat) {
        toolbarLeading.constant += dx
        toolbarTop.constant += dy
        clampToolbar()
    }

    private func clampToolbar() {
        annotationToolbar.layoutSubtreeIfNeeded()
        let size = annotationToolbar.fittingSize
        let bounds = view.bounds
        let inset: CGFloat = 8
        let maxX = max(inset, bounds.width - size.width - inset)
        let maxY = max(inset, bounds.height - size.height - inset)
        toolbarLeading.constant = min(max(inset, toolbarLeading.constant), maxX)
        toolbarTop.constant = min(max(inset, toolbarTop.constant), maxY)
    }

    private func persistToolbarPosition() {
        UserDefaults.standard.set(Double(toolbarLeading.constant), forKey: "xeil.toolbarX")
        UserDefaults.standard.set(Double(toolbarTop.constant), forKey: "xeil.toolbarY")
    }

    private func resetToolbarPosition() {
        UserDefaults.standard.removeObject(forKey: "xeil.toolbarX")
        UserDefaults.standard.removeObject(forKey: "xeil.toolbarY")
        annotationToolbar.layoutSubtreeIfNeeded()
        let size = annotationToolbar.fittingSize
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.2
            ctx.allowsImplicitAnimation = true
            toolbarLeading.animator().constant = max(8, (view.bounds.width - size.width) / 2)
            toolbarTop.animator().constant = 16
        }
    }

    private func applyToolbarVisibility(animated: Bool) {
        let show = toolbarVisible
        let target: CGFloat = show ? 1.0 : 0.0
        if show {
            annotationToolbar.isHidden = false
        }
        if animated {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.18
                annotationToolbar.animator().alphaValue = target
            }, completionHandler: { [weak self] in
                guard let self, !self.toolbarVisible else { return }
                self.annotationToolbar.isHidden = true
            })
        } else {
            annotationToolbar.alphaValue = target
            annotationToolbar.isHidden = !show
        }
    }

    func toggleAnnotationToolbar() { toolbarVisible.toggle() }

    private func backgroundColor() -> NSColor {
        darkMode ? NSColor(white: 0.12, alpha: 1) : NSColor(white: 0.92, alpha: 1)
    }

    // MARK: - Public actions

    func openDocument() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType.pdf]
        panel.allowsMultipleSelection = false
        panel.begin { [weak self] resp in
            guard resp == .OK, let url = panel.url else { return }
            self?.loadPDF(at: url)
        }
    }

    func loadPDF(at url: URL) {
        guard let doc = PDFDocument(url: url) else {
            NSAlert.show("Could not open PDF.")
            return
        }
        vimKeys.reset()
        vimScrollTarget = nil
        clearVimSequenceFeedback()
        endVimLinkHints()
        vimHelpVisible = false
        vimOverlay.setHelpVisible(false)
        currentURL = url
        cachedTickLayout = nil
        store.load(for: url)
        doc.delegate = docDelegate
        XeilPDFPage.setDarkMode(darkMode, for: doc)
        store.apply(to: doc)
        configureAnnotationRendering(in: doc)
        pdfView.document = doc
        annotationOverlay.refresh()
        view.window?.title = url.lastPathComponent
        applyBackgroundColor()
        annotationUndo.removeAllActions()
        clearFindState()
        loadOutline(for: doc)
#if XEIL_AI_GUIDE
        aiGuide?.documentDidChange(url: url)
#endif
        NotificationCenter.default.removeObserver(self, name: .PDFViewSelectionChanged, object: nil)
        NotificationCenter.default.removeObserver(self, name: .PDFViewPageChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(pdfSelectionChanged(_:)),
                                               name: .PDFViewSelectionChanged, object: pdfView)
        NotificationCenter.default.addObserver(self, selector: #selector(pdfPageChanged(_:)),
                                               name: .PDFViewPageChanged, object: pdfView)
    }

    /// PDFKit's native markup appearance assumes light paper. In dark mode
    /// source markup is hidden and AnnotationMarkupOverlayView redraws it
    /// above the PDF with dark-surface-aware blending.
    private func configureAnnotationRendering(
        in document: PDFDocument?,
        darkMode override: Bool? = nil
    ) {
        XeilPDFPage.configureAnnotationAppearance(
            in: document,
            darkMode: override ?? darkMode
        )
    }

    func toggleDark() { darkMode.toggle() }

#if XEIL_AI_GUIDE
    // MARK: - AI Guided Reading (decoupled feature; see AIGuide*.swift)

    /// Toggle the AI Guided Reading mode. The `AIGuideController` owns all of
    /// the feature's state and UI; this is the only entry point core Xeil
    /// needs, keeping the reader decoupled from the AI code.
    func toggleAIGuide() {
        if aiGuide == nil {
            aiGuide = AIGuideController(
                pdfView: pdfView,
                hostView: view,
                reserveRightInset: { [weak self] width in self?.reserveRightInset(width) },
                isDarkMode: { [weak self] in self?.darkMode ?? false })
            aiGuide?.documentDidChange(url: currentURL)
        }
        aiGuide?.toggle()
    }

    /// Reserve `width` points on the right edge for the AI panel by insetting
    /// the PDFView. While the panel owns the right rail, hide the outline-nav and
    /// find-tick strips — they pin to the PDFView's (now inset) trailing edge and
    /// would otherwise float over the page at the panel's border. The AI panel
    /// provides its own section navigation. Restore them when the panel closes.
    private func reserveRightInset(_ width: CGFloat) {
        let reserving = width > 0
        rightRailReserved = reserving
        outlineNav.isHidden = reserving || outlineNav.entries.isEmpty
        scrollTicks.isHidden = reserving || findMatches.isEmpty
        pdfTrailing.constant = -width
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.2
            ctx.allowsImplicitAnimation = true
            view.layoutSubtreeIfNeeded()
        }
    }
#endif

    // MARK: - Outline (TOC) sidebar

    private func loadOutline(for doc: PDFDocument) {
        let entries = collectMajorOutlineEntries(in: doc)
        outlineNav.setEntries(entries)
        outlineNav.isHidden = entries.isEmpty || rightRailReserved
        // Shift the find-ticks strip inboard when the outline nav is visible.
        // Layout: trailing edge → 16pt scroller gutter → 20pt outline nav
        // → 4pt gap → 12pt find ticks. So the find-ticks trailing constant
        // becomes -(16 + 20 + 4) = -40 when the nav is showing, else 0.
        findTicksTrailing.constant = entries.isEmpty ? 0 : -40
        view.needsLayout = true
        updateCurrentOutlineIndex()
    }

    /// Walk the outline tree and surface only the top-level entries
    /// ("major sections"). Falls back to all entries if the root has a
    /// single child that itself contains all the meaningful entries
    /// (some PDFs wrap their TOC in one collapsing root).
    private func collectMajorOutlineEntries(in doc: PDFDocument) -> [OutlineNavSidebar.Entry] {
        guard let root = doc.outlineRoot, root.numberOfChildren > 0 else { return [] }
        var top: [PDFOutline] = []
        for i in 0..<root.numberOfChildren {
            if let c = root.child(at: i) { top.append(c) }
        }
        // Unwrap a single-child root one level if it appears to be a
        // collapsing wrapper (e.g., "Table of Contents" with the actual
        // sections one level deeper).
        if top.count == 1, top[0].numberOfChildren > 1 {
            let only = top[0]
            top.removeAll()
            for i in 0..<only.numberOfChildren {
                if let c = only.child(at: i) { top.append(c) }
            }
        }
        var out: [OutlineNavSidebar.Entry] = []
        out.reserveCapacity(top.count)
        for entry in top {
            let title = (entry.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { continue }
            let dest = entry.destination ?? (entry.action as? PDFActionGoTo)?.destination
            guard let page = dest?.page else { continue }
            let idx = doc.index(for: page)
            guard idx != NSNotFound else { continue }
            out.append(.init(title: title, pageIndex: idx, outline: entry))
        }
        return out
    }

    @objc private func pdfPageChanged(_ note: Notification) {
        updateCurrentOutlineIndex()
    }

    /// Mark the last outline entry whose start page is at or before the
    /// current page as the "current" section.
    private func updateCurrentOutlineIndex() {
        guard let doc = pdfView.document, let cur = pdfView.currentPage else {
            outlineNav.setCurrentIndex(-1)
            return
        }
        let curIdx = doc.index(for: cur)
        var best = -1
        for (i, e) in outlineNav.entries.enumerated() {
            if e.pageIndex <= curIdx { best = i } else { break }
        }
        outlineNav.setCurrentIndex(best)
    }

    private func goToOutline(_ entry: PDFOutline) {
        if let dest = entry.destination {
            pdfView.go(to: dest)
        } else if let action = entry.action {
            pdfView.perform(action)
        }
        // PDFViewPageChanged will follow; index updates from there.
    }

    func zoomIn() { animateScale(pdfView.scaleFactor * 1.25) }
    func zoomOut() { animateScale(pdfView.scaleFactor / 1.25) }
    func zoomReset() { animateScale(pdfView.scaleFactorForSizeToFit) }

    private func animateScale(_ target: CGFloat) {
        let clamped = max(pdfView.minScaleFactor, min(pdfView.maxScaleFactor, target))
        // PDFView re-renders the bitmap at the new scale, but during the
        // ~50–150 ms it takes, it keeps the previous pixels on screen
        // and CSS-scales the view layer — so the transition is smooth
        // out of the box. No flash because there's no DOM teardown.
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            pdfView.animator().scaleFactor = clamped
        })
    }

    func navBack() { if pdfView.canGoBack { pdfView.goBack(nil) } }
    func navForward() { if pdfView.canGoForward { pdfView.goForward(nil) } }

    // MARK: - Find

    /// Show the find bar (⌘F). Idempotent — re-running while open just
    /// refocuses the field with all text selected.
    @objc func showFindBar(_ sender: Any?) {
        presentFindBar(vimEntry: false)
    }

    private func showVimFind() {
        presentFindBar(vimEntry: true)
    }

    private func presentFindBar(vimEntry: Bool) {
        vimFindEntry = vimEntry
        if !findBarVisible {
            findBarVisible = true
            findBar.isHidden = false
            findBar.layoutSubtreeIfNeeded()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                findBarTop.animator().constant = 12
            }
        }
        // Cmd-F keeps the Safari-style selected-text seed. Vimium's `/`
        // instead reuses/selects the prior query without navigating until
        // the user submits it.
        if !vimEntry, let sel = pdfView.currentSelection?.string, !sel.isEmpty {
            findBar.query = sel
            runFind()
        }
        DispatchQueue.main.async { [weak self] in self?.findBar.focusField() }
    }

    @objc func findNext(_ sender: Any?) { advanceFind(by: +1) }
    @objc func findPrevious(_ sender: Any?) { advanceFind(by: -1) }

    private func submitFind(backwards: Bool) {
        if vimFindEntry {
            findDebounce?.cancel()
            runFind()
            if backwards { advanceFind(by: -1) }
            vimFindEntry = false
            focusPDFForVimNavigation()
        } else {
            advanceFind(by: backwards ? -1 : 1)
        }
    }

    private func focusPDFForVimNavigation() {
        // PDFView.go(to:) can asynchronously reclaim first responder for an
        // internal document subview. Move focus on the next run-loop turn so
        // n/N and the rest of normal mode keep reaching XeilPDFView.keyDown.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard let window = self.pdfView.window else { return }
            window.makeFirstResponder(nil)
            window.makeFirstResponder(self.pdfView)
        }
    }

    private func closeFindBar() {
        guard findBarVisible else { return }
        findBarVisible = false
        vimFindEntry = false
        findDebounce?.cancel()
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.15
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            findBarTop.animator().constant = -60
        }, completionHandler: { [weak self] in
            guard let self = self, !self.findBarVisible else { return }
            self.findBar.isHidden = true
        })
        pdfView.highlightedSelections = nil
        scrollTicks.positions = []
        scrollTicks.isHidden = true
        pdfView.window?.makeFirstResponder(pdfView)
    }

    private func clearFindState() {
        findMatches = []
        findIndex = -1
        pdfView.highlightedSelections = nil
        scrollTicks.positions = []
        scrollTicks.currentIndex = -1
        scrollTicks.isHidden = true
        findBar.setCounter(current: 0, total: 0)
    }

    /// Debounce 150 ms so we don't run a full document scan on every
    /// keystroke while the user is still typing.
    private func scheduleFind() {
        findDebounce?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.runFind() }
        findDebounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    private func runFind() {
        let query = findBar.query
        guard !query.isEmpty, let doc = pdfView.document else {
            clearFindState()
            return
        }

        let matches: [PDFSelection]
        var compileError = false
        if findBar.fuzzy {
            matches = Self.fuzzySearch(in: doc, query: query,
                                       caseInsensitive: !findBar.caseSensitive)
        } else if findBar.regex {
            switch regexSearch(in: doc, pattern: query,
                               caseInsensitive: !findBar.caseSensitive) {
            case .success(let m): matches = m
            case .failure: matches = []; compileError = true
            }
        } else {
            var opts: NSString.CompareOptions = []
            if !findBar.caseSensitive { opts.insert(.caseInsensitive) }
            // PDFDocument.findString already walks pages in order and
            // returns selections sorted by document position.
            matches = doc.findString(query, withOptions: opts)
        }

        findMatches = matches
        // Color each selection yellow so PDFView renders every match as
        // a visible translucent box (the default selection color is too
        // subtle against dark mode). The active match still gets its own
        // distinct highlight via setCurrentSelection.
        let matchColor = NSColor.systemYellow.withAlphaComponent(0.55)
        for sel in matches { sel.color = matchColor }
        pdfView.highlightedSelections = matches.isEmpty ? nil : matches
        scrollTicks.positions = matches.isEmpty ? [] : computeTickPositions(for: matches)
        scrollTicks.isHidden = matches.isEmpty || rightRailReserved

        if compileError {
            findIndex = -1
            findBar.setCounter(current: 0, total: 0, error: true)
        } else if matches.isEmpty {
            findIndex = -1
            findBar.setCounter(current: 0, total: 0)
        } else {
            // Pick the first match at or after the currently-visible page,
            // so toggling options doesn't yank the user back to page 1.
            let pageIdx = pdfView.currentPage.flatMap { doc.index(for: $0) } ?? 0
            findIndex = matches.firstIndex { sel in
                guard let p = sel.pages.first else { return false }
                return doc.index(for: p) >= pageIdx
            } ?? 0
            showMatch(at: findIndex)
        }
    }

    private func advanceFind(by step: Int) {
        // If the bar has a query but we never ran (e.g. options changed
        // while empty), run synchronously so ⌘G works immediately.
        if findMatches.isEmpty, !findBar.query.isEmpty {
            findDebounce?.cancel()
            runFind()
        }
        guard !findMatches.isEmpty else { return }
        let n = findMatches.count
        findIndex = ((findIndex + step) % n + n) % n
        showMatch(at: findIndex)
    }

    private func showMatch(at index: Int) {
        guard index >= 0, index < findMatches.count else { return }
        let sel = findMatches[index]
        pdfView.setCurrentSelection(sel, animate: true)
        pdfView.go(to: sel)
        // Re-assert highlight list — setCurrentSelection can drop it on
        // some PDFKit versions.
        pdfView.highlightedSelections = findMatches
        findBar.setCounter(current: index, total: findMatches.count)
        scrollTicks.currentIndex = index
    }

    /// Translate match selections to normalized 0…1 vertical positions
    /// in the document (0 = top of page 1, 1 = bottom of last page).
    /// Accounts for display box and page rotation, and caches cumulative
    /// page heights per document so repeated searches avoid re-scanning pages.
    private func computeTickPositions(for matches: [PDFSelection]) -> [Double] {
        guard let doc = pdfView.document, doc.pageCount > 0 else { return [] }
        let box = pdfView.displayBox
        let docID = ObjectIdentifier(doc)
        let offsets: [Double]
        let total: Double
        if let cached = cachedTickLayout, cached.docID == docID, cached.box == box {
            offsets = cached.offsets
            total = cached.total
        } else {
            var builtOffsets: [Double] = []
            builtOffsets.reserveCapacity(doc.pageCount)
            var sum: Double = 0
            for i in 0..<doc.pageCount {
                builtOffsets.append(sum)
                if let p = doc.page(at: i) {
                    let displayRect = p.bounds(for: box).applying(p.transform(for: box)).standardized
                    sum += Double(displayRect.height)
                }
            }
            cachedTickLayout = (docID, box, builtOffsets, sum)
            offsets = builtOffsets
            total = sum
        }
        guard total > 0 else { return [] }
        return matches.map { sel -> Double in
            guard let page = sel.pages.first else { return 0 }
            let idx = doc.index(for: page)
            guard idx >= 0, idx < offsets.count else { return 0 }
            let transform = page.transform(for: box)
            let displayBounds = page.bounds(for: box).applying(transform).standardized
            let selDisplay = sel.bounds(for: page).applying(transform).standardized
            let yFromTop = Double(displayBounds.maxY - selDisplay.maxY)
            return min(1.0, max(0.0, (offsets[idx] + yFromTop) / total))
        }
    }

    /// fzf-style fuzzy search: each character of the query must appear
    /// in order within a bounded window of the page text (not
    /// necessarily contiguous). Operates directly on contiguous UTF-16
    /// arrays and jumps to the next occurrence of `q[0]` so non-matching
    /// pages scan in O(T) rather than O(T^2).
    static func fuzzySearch(in doc: PDFDocument, query: String,
                            caseInsensitive: Bool) -> [PDFSelection] {
        let qStr = caseInsensitive ? query.lowercased() : query
        let qBuf = Array(qStr.utf16)
        let qLen = qBuf.count
        guard qLen > 0 else { return [] }
        let firstChar = qBuf[0]
        let maxSpan = max(qLen * 4, 24)

        var out: [PDFSelection] = []
        out.reserveCapacity(64)
        for i in 0..<doc.pageCount {
            guard let page = doc.page(at: i), let raw = page.string else { continue }
            let text = caseInsensitive ? raw.lowercased() : raw
            let tBuf = Array(text.utf16)
            let tLen = tBuf.count
            guard tLen >= qLen else { continue }

            var pos = 0
            let lastStart = tLen - qLen
            while pos <= lastStart {
                // Fast-skip to the next occurrence of the first query code unit.
                while pos <= lastStart && tBuf[pos] != firstChar {
                    pos += 1
                }
                guard pos <= lastStart else { break }

                var qi = 1
                var ti = pos + 1
                let limit = min(tLen, pos + maxSpan)
                while ti < limit && qi < qLen {
                    if tBuf[ti] == qBuf[qi] { qi += 1 }
                    ti += 1
                }
                if qi == qLen {
                    let range = NSRange(location: pos, length: ti - pos)
                    if let sel = page.selection(for: range) { out.append(sel) }
                    pos = ti
                } else {
                    pos += 1
                }
            }
        }
        return out
    }

    /// Regex search across all pages. NSRegularExpression operates on
    /// UTF-16 code-unit ranges, and `PDFPage.selection(for:)` also takes
    /// an NSRange against `page.string` — same indexing, so ranges map
    /// directly.
    private enum RegexResult { case success([PDFSelection]), failure }
    private func regexSearch(in doc: PDFDocument, pattern: String,
                             caseInsensitive: Bool) -> RegexResult {
        var opts: NSRegularExpression.Options = []
        if caseInsensitive { opts.insert(.caseInsensitive) }
        let re: NSRegularExpression
        do {
            re = try NSRegularExpression(pattern: pattern, options: opts)
        } catch {
            return .failure
        }
        var out: [PDFSelection] = []
        out.reserveCapacity(64)
        for i in 0..<doc.pageCount {
            guard let page = doc.page(at: i), let s = page.string else { continue }
            let ns = s as NSString
            let full = NSRange(location: 0, length: ns.length)
            re.enumerateMatches(in: s, options: [], range: full) { result, _, _ in
                guard let r = result, r.range.length > 0,
                      let sel = page.selection(for: r.range) else { return }
                out.append(sel)
            }
        }
        return .success(out)
    }


    @objc func highlightSelection() { applyOrToggle(.highlight, immediate: pdfView.currentSelection != nil) }
    @objc func underlineSelection() { applyOrToggle(.underline, immediate: pdfView.currentSelection != nil) }
    @objc func strikethroughSelection() { applyOrToggle(.strikeOut, immediate: pdfView.currentSelection != nil) }
    @objc func addStickyNote() {
        // Sticky note doesn't need a selection. Place at selection if
        // present, else at top-left of current page.
        addStickyNoteAtCurrentLocation()
    }

    /// Toolbar-button entry points: these always toggle the sticky tool
    /// mode regardless of whether there's a current selection. Selectors
    /// are wired from AnnotationToolbar.
    @objc func toolbarHighlight() { toggleTool(.highlight) }
    @objc func toolbarUnderline() { toggleTool(.underline) }
    @objc func toolbarStrikethrough() { toggleTool(.strikeOut) }
    @objc func toolbarStickyNote() { toggleTool(.note) }
    @objc func toolbarEraser() { toggleTool(.eraser) }

    /// Click-an-annotation eraser. Activated when activeTool == .eraser
    /// via a local NSEvent monitor that intercepts mouseDown on the PDF
    /// view, finds the annotation under the click, and removes it.
    private func updateEraserMonitor() {
        if activeTool == .eraser {
            if eraserMonitor == nil {
                eraserMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] event in
                    self?.handleEraserClick(event) ?? event
                }
                NSCursor.disappearingItem.push()
            }
        } else if let m = eraserMonitor {
            NSEvent.removeMonitor(m)
            eraserMonitor = nil
            NSCursor.pop()
        }
    }

    private func handleEraserClick(_ event: NSEvent) -> NSEvent? {
        guard activeTool == .eraser else { return event }
        guard let window = event.window, window === view.window else { return event }
        let pointInView = pdfView.convert(event.locationInWindow, from: nil)
        guard pdfView.bounds.contains(pointInView) else { return event }
        guard let page = pdfView.page(for: pointInView, nearest: false) else { return event }
        let pointInPage = pdfView.convert(pointInView, to: page)
        // Hit-test directly instead of `page.annotation(at:)`, which skips
        // dark-mode markup because `shouldDisplay` is temporarily false.
        guard let ann = Self.hitTestRemovableAnnotation(
            on: page,
            at: pointInPage,
            darkMode: darkMode
        ) else { return event }
        performBatchedAnnotationMutation {
            removeAnnotation(ann, from: page)
            return 1
        }
        return nil   // consume — don't start a text selection on top of the erased annotation
    }

    static func hitTestRemovableAnnotation(
        on page: PDFPage,
        at pointInPage: CGPoint,
        darkMode: Bool
    ) -> PDFAnnotation? {
        for ann in page.annotations.reversed() {
            guard XeilAnnotationKind.isRemovable(ann),
                  XeilPDFPage.isUserVisible(ann, darkMode: darkMode) else { continue }
            if ann.bounds.insetBy(dx: -2, dy: -2).contains(pointInPage) {
                return ann
            }
        }
        return nil
    }

    /// Nuclear option: remove every user annotation on the visible pages.
    /// Wired to Annotate → Erase All On Page (⇧⌘H).
    @objc func eraseAllOnVisiblePages() {
        let pages = pdfView.visiblePages.isEmpty
            ? [pdfView.currentPage].compactMap { $0 }
            : pdfView.visiblePages
        performBatchedAnnotationMutation {
            var removed = 0
            for page in pages {
                for ann in Array(page.annotations) where XeilAnnotationKind.isRemovable(ann) {
                    removeAnnotation(ann, from: page)
                    removed += 1
                }
            }
            return removed
        }
    }

    private func applyOrToggle(_ kind: AnnotationToolKind, immediate: Bool) {
        if immediate {
            applyTool(kind)
            return
        }
        toggleTool(kind)
    }

    private func toggleTool(_ kind: AnnotationToolKind) {
        if activeTool == kind {
            activeTool = nil
        } else {
            activeTool = kind
        }
    }

    private func applyTool(_ kind: AnnotationToolKind) {
        switch kind {
        case .highlight: addLineAnnotations(type: .highlight, color: NSColor.systemYellow.withAlphaComponent(0.4))
        case .underline: addLineAnnotations(type: .underline, color: .systemBlue)
        case .strikeOut: addLineAnnotations(type: .strikeOut, color: .systemRed)
        case .note: addStickyNoteAtCurrentLocation()
        case .eraser: eraseAnnotationsInSelection()
        }
    }

    /// Remove every user-annotation that overlaps the current text
    /// selection's per-line bounding boxes. Lets the user drag-select a
    /// region with the eraser armed to wipe a whole paragraph's worth of
    /// highlights/underlines/etc. at once.
    private func eraseAnnotationsInSelection() {
        guard let sel = pdfView.currentSelection else { return }
        performBatchedAnnotationMutation {
            var removed = 0
            var seen = Set<ObjectIdentifier>()  // dedupe annotations spanning multiple lines
            for line in sel.selectionsByLine() {
                for page in line.pages {
                    let selBounds = line.bounds(for: page)
                    for ann in Array(page.annotations) {
                        let id = ObjectIdentifier(ann)
                        if seen.contains(id) { continue }
                        guard XeilAnnotationKind.isRemovable(ann) else { continue }
                        if ann.bounds.intersects(selBounds) {
                            seen.insert(id)
                            removeAnnotation(ann, from: page)
                            removed += 1
                        }
                    }
                }
            }
            return removed
        }
        pdfView.clearSelection()
    }

    @objc private func pdfSelectionChanged(_ note: Notification) {
        guard activeTool != nil else { return }
        // Debounce: selection-changed fires continuously during mouse
        // drag. We wait for the drag to settle, then apply.
        selectionDebounce?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self, let tool = self.activeTool else { return }
            // Only apply if there's an actual selection with text.
            guard let sel = self.pdfView.currentSelection,
                  !sel.selectionsByLine().isEmpty else { return }
            self.applyTool(tool)
        }
        selectionDebounce = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: item)
    }

    /// Groups multi-annotation mutations into a single undo action and flushes
    /// overlay + disk persistence once at the end instead of per annotation.
    private func performBatchedAnnotationMutation(_ work: () -> Int) {
        let wasBatching = batchingPersistence
        batchingPersistence = true
        annotationUndo.beginUndoGrouping()
        let mutated = work()
        annotationUndo.endUndoGrouping()
        batchingPersistence = wasBatching
        if mutated > 0 && !wasBatching {
            annotationOverlay.refresh()
            persistAnnotations()
        }
    }

    private func addAnnotation(_ ann: PDFAnnotation, to page: PDFPage) {
        XeilPDFPage.configureAnnotationAppearance(ann, darkMode: darkMode)
        page.addAnnotation(ann)
        annotationDidChange(on: page)
        annotationUndo.registerUndo(withTarget: self) { target in
            target.removeAnnotation(ann, from: page)
        }
        annotationUndo.setActionName("Annotation")
        if !batchingPersistence { persistAnnotations() }
    }

    private func removeAnnotation(_ ann: PDFAnnotation, from page: PDFPage) {
        page.removeAnnotation(ann)
        annotationDidChange(on: page)
        annotationUndo.registerUndo(withTarget: self) { target in
            target.addAnnotation(ann, to: page)
        }
        annotationUndo.setActionName("Remove Annotation")
        if !batchingPersistence { persistAnnotations() }
    }

    private func annotationDidChange(on page: PDFPage) {
        pdfView.annotationsChanged(on: page)
        if !batchingPersistence {
            annotationOverlay.refresh()
        }
    }

    private func addStickyNoteAtCurrentLocation() {
        let targetPage: PDFPage
        let bounds: CGRect
        if let sel = pdfView.currentSelection,
           let first = sel.selectionsByLine().first,
           let pg = first.pages.first {
            targetPage = pg
            let r = first.bounds(for: pg)
            bounds = CGRect(x: r.minX, y: r.maxY - 20, width: 20, height: 20)
        } else if let page = pdfView.currentPage {
            targetPage = page
            let pageBounds = page.bounds(for: .cropBox)
            bounds = CGRect(x: pageBounds.minX + 36, y: pageBounds.maxY - 56, width: 20, height: 20)
        } else {
            return
        }
        let ann = PDFAnnotation(bounds: bounds, forType: .text, withProperties: nil)
        ann.color = .systemOrange
        ann.contents = ""
        ann.iconType = .note
        addAnnotation(ann, to: targetPage)
        pdfView.clearSelection()
    }

    private func addLineAnnotations(type: PDFAnnotationSubtype, color: NSColor) {
        guard let sel = pdfView.currentSelection else { return }
        performBatchedAnnotationMutation {
            var added = 0
            for line in sel.selectionsByLine() {
                for page in line.pages {
                    let bounds = line.bounds(for: page)
                    let ann = PDFAnnotation(bounds: bounds, forType: type, withProperties: nil)
                    ann.color = color
                    ann.contents = line.string
                    addAnnotation(ann, to: page)
                    added += 1
                }
            }
            return added
        }
        pdfView.clearSelection()
    }

    private func persistAnnotations() {
        guard let url = currentURL, let doc = pdfView.document else { return }
        store.snapshot(from: doc)
        store.save(for: url)
    }

    func exportAnnotated() {
        guard let url = currentURL, let doc = pdfView.document else {
            NSAlert.show("No PDF is loaded.")
            return
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType.pdf]
        panel.nameFieldStringValue = url.deletingPathExtension().lastPathComponent + " (annotated).pdf"
        panel.begin { resp in
            guard resp == .OK, let out = panel.url else { return }
            let wasDark = XeilPDFPage.isDarkMode(for: doc)
            // PDFDocument.write(to:) invokes PDFPage.draw(with:to:), so
            // dark mode must be disabled for this document during export to
            // avoid burning inverted pages into the output PDF.
            XeilPDFPage.setDarkMode(false, for: doc)
            XeilPDFPage.configureAnnotationAppearance(in: doc, darkMode: false)
            defer {
                XeilPDFPage.setDarkMode(wasDark, for: doc)
                XeilPDFPage.configureAnnotationAppearance(in: doc, darkMode: wasDark)
            }
            if !doc.write(to: out) {
                NSAlert.show("Failed to write annotated PDF.")
            }
        }
    }

    func saveSidecar() {
        persistAnnotations()
    }
}

private extension NSAlert {
    static func show(_ msg: String) {
        let a = NSAlert(); a.messageText = msg; a.runModal()
    }
}
