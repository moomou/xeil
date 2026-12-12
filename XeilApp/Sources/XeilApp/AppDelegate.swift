import AppKit
import PDFKit

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var windows: [NSWindow] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMenu()
        // If launched with a file, `application(open:)` opens a window before
        // this fires; otherwise open one blank window after a short grace period.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, self.windows.isEmpty else { return }
            _ = self.openWindow(loading: nil)
        }
    }

    /// Returns the controller bound to a given window (or nil).
    private func controller(for window: NSWindow?) -> PDFViewController? {
        window?.contentViewController as? PDFViewController
    }

    /// Controller backing the current key window, falling back to main.
    private var activeController: PDFViewController? {
        controller(for: NSApp.keyWindow) ?? controller(for: NSApp.mainWindow) ?? windows.last.flatMap(controller(for:))
    }

    /// Build a new window + controller; optionally load a URL into it.
    @discardableResult
    private func openWindow(loading url: URL?) -> NSWindow {
        let controller = PDFViewController()
        let win = XeilWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 900),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        win.onVimKey = { [weak controller] key in
            controller?.handleVimKey(key) ?? false
        }
        win.title = url?.lastPathComponent ?? "Xeil"
        win.titlebarAppearsTransparent = true
        win.contentViewController = controller
        // contentViewController= shrinks the window to the VC's view size
        // (empty for a fresh VC). Force the content size back to 1200x900.
        win.setContentSize(NSSize(width: 1200, height: 900))
        win.delegate = self
        win.isReleasedWhenClosed = false
        // Cascade off the most recently opened window; first window centers.
        if let last = windows.last {
            let p = last.frame.origin
            win.setFrameOrigin(NSPoint(x: p.x + 24, y: p.y - 24))
        } else {
            win.center()
        }
        windows.append(win)
        win.makeKeyAndOrderFront(nil)
        if let url = url { controller.loadPDF(at: url) }
        return win
    }

    /// Hand back the closing window's controller's undo manager so the
    /// standard Edit ▸ Undo / Redo items dispatched via undo:/redo:
    /// resolve to the right per-document stack.
    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? {
        controller(for: window)?.undoManager
    }

    func windowWillClose(_ notification: Notification) {
        guard let win = notification.object as? NSWindow else { return }
        windows.removeAll { $0 === win }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { true }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls { openOrReuse(for: url) }
    }
    func application(_ sender: NSApplication, openFile filename: String) -> Bool {
        openOrReuse(for: URL(fileURLWithPath: filename))
        return true
    }

    /// If a blank window (no document loaded) exists, reuse it for the
    /// first incoming URL; otherwise spawn a new window. Re-opening the
    /// same URL focuses the existing window instead of duplicating it.
    private func openOrReuse(for url: URL) {
        if let existing = windows.first(where: { controller(for: $0)?.currentURL == url }) {
            existing.makeKeyAndOrderFront(nil)
            return
        }
        if let blank = windows.first(where: { controller(for: $0)?.currentURL == nil }) {
            blank.makeKeyAndOrderFront(nil)
            controller(for: blank)?.loadPDF(at: url)
            return
        }
        openWindow(loading: url)
    }

    /// Vimium's J/K tab navigation maps to Xeil's document windows. Use the
    /// stable creation order rather than z-order, which changes after every
    /// activation and would otherwise bounce between two windows.
    func cycleDocumentWindow(from current: NSWindow?, by offset: Int) {
        guard windows.count > 1,
              let current,
              let index = windows.firstIndex(where: { $0 === current }) else { return }
        let count = windows.count
        let step = offset % count
        let target = ((index + step) % count + count) % count
        windows[target].makeKeyAndOrderFront(nil)
    }

    private func installMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(item("About Xeil", #selector(showAboutPanel), "", modifiers: []))
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "Quit Xeil", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        let fileItem = NSMenuItem()
        main.addItem(fileItem)
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(item("New Window", #selector(newWindow), "n"))
        fileMenu.addItem(item("Open…", #selector(openDocument), "o"))
        fileMenu.addItem(item("Export Annotated PDF…", #selector(exportAnnotated), "e"))
        fileMenu.addItem(item("Save Annotations", #selector(saveSidecar), "s"))
        fileMenu.addItem(NSMenuItem.separator())
        let closeItem = NSMenuItem(title: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        closeItem.keyEquivalentModifierMask = [.command]
        fileMenu.addItem(closeItem)
        fileItem.submenu = fileMenu

        let editItem = NSMenuItem()
        main.addItem(editItem)
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"))
        let redoItem = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSStandardKeyBindingResponding.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(item("Find…", #selector(showFindBar(_:)), "f"))
        editMenu.addItem(item("Find Next", #selector(findNext(_:)), "g"))
        editMenu.addItem(item("Find Previous", #selector(findPrevious(_:)), "g",
                              modifiers: [.command, .shift]))
        editItem.submenu = editMenu

        let annotateItem = NSMenuItem()
        main.addItem(annotateItem)
        let annotateMenu = NSMenu(title: "Annotate")
        annotateMenu.addItem(item("Highlighter Tool", #selector(toolbarHighlight), "1"))
        annotateMenu.addItem(item("Underline Tool",   #selector(toolbarUnderline), "2"))
        annotateMenu.addItem(item("Strikethrough Tool", #selector(toolbarStrikethrough), "3"))
        annotateMenu.addItem(item("Sticky Note Tool", #selector(toolbarStickyNote), "4"))
        annotateMenu.addItem(item("Eraser Tool", #selector(toolbarEraser), "5"))
        annotateMenu.addItem(NSMenuItem.separator())
        annotateMenu.addItem(item("Apply Highlight to Selection", #selector(highlightSelection), "h"))
        annotateMenu.addItem(item("Apply Underline to Selection", #selector(underlineSelection), "u"))
        annotateMenu.addItem(item("Apply Strikethrough to Selection", #selector(strikethroughSelection), "u",
                                  modifiers: [.command, .shift]))
        annotateMenu.addItem(item("Add Sticky Note", #selector(addStickyNote), "n",
                                  modifiers: [.command, .control]))
        annotateMenu.addItem(NSMenuItem.separator())
        annotateMenu.addItem(item("Erase All On Page", #selector(eraseAllOnVisiblePages), "H",
                                  modifiers: [.command, .shift]))
        annotateItem.submenu = annotateMenu

        let viewItem = NSMenuItem()
        main.addItem(viewItem)
        let viewMenu = NSMenu(title: "View")
        viewMenu.addItem(item("Toggle Annotation Toolbar", #selector(toggleAnnotationToolbar), "t"))
        viewMenu.addItem(item("Toggle Dark Mode", #selector(toggleDark), "D",
                              modifiers: [.command, .shift]))
#if XEIL_AI_GUIDE
        viewMenu.addItem(item("AI Guided Reading", #selector(toggleAIGuide), "A",
                              modifiers: [.command, .shift]))
#endif
        viewMenu.addItem(NSMenuItem.separator())
        viewMenu.addItem(item("Back", #selector(navBack), "["))
        viewMenu.addItem(item("Forward", #selector(navForward), "]"))
        viewMenu.addItem(NSMenuItem.separator())
        viewMenu.addItem(item("Zoom In", #selector(zoomIn), "+"))
        let zinAlt = item("Zoom In", #selector(zoomIn), "=")
        zinAlt.isAlternate = true
        viewMenu.addItem(zinAlt)
        viewMenu.addItem(item("Zoom Out", #selector(zoomOut), "-"))
        viewMenu.addItem(item("Actual Size", #selector(zoomReset), "0"))
        viewItem.submenu = viewMenu

        NSApp.mainMenu = main
    }

    private func item(_ title: String, _ action: Selector, _ key: String,
                      modifiers: NSEvent.ModifierFlags = [.command]) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: action, keyEquivalent: key)
        it.keyEquivalentModifierMask = modifiers
        it.target = self
        return it
    }

    @objc func showAboutPanel() {
        NSApp.orderFrontStandardAboutPanel(
            options: XeilAboutInfo.options(from: Bundle.main.infoDictionary)
        )
    }

    @objc func newWindow() { openWindow(loading: nil) }
    @objc func openDocument() { (activeController ?? openWindow(loading: nil).contentViewController as? PDFViewController)?.openDocument() }
    @objc func exportAnnotated() { activeController?.exportAnnotated() }
    @objc func saveSidecar() { activeController?.saveSidecar() }
    @objc func highlightSelection() { activeController?.highlightSelection() }
    @objc func underlineSelection() { activeController?.underlineSelection() }
    @objc func strikethroughSelection() { activeController?.strikethroughSelection() }
    @objc func addStickyNote() { activeController?.addStickyNote() }
    @objc func toggleDark() { activeController?.toggleDark() }
#if XEIL_AI_GUIDE
    @objc func toggleAIGuide() { activeController?.toggleAIGuide() }
#endif
    @objc func toggleAnnotationToolbar() { activeController?.toggleAnnotationToolbar() }
    @objc func toolbarHighlight() { activeController?.toolbarHighlight() }
    @objc func toolbarUnderline() { activeController?.toolbarUnderline() }
    @objc func toolbarStrikethrough() { activeController?.toolbarStrikethrough() }
    @objc func toolbarStickyNote() { activeController?.toolbarStickyNote() }
    @objc func toolbarEraser() { activeController?.toolbarEraser() }
    @objc func eraseAllOnVisiblePages() { activeController?.eraseAllOnVisiblePages() }
    @objc func navBack() { activeController?.navBack() }
    @objc func navForward() { activeController?.navForward() }
    @objc func zoomIn() { activeController?.zoomIn() }
    @objc func zoomOut() { activeController?.zoomOut() }
    @objc func zoomReset() { activeController?.zoomReset() }
    @objc func showFindBar(_ sender: Any?) { activeController?.showFindBar(sender) }
    @objc func findNext(_ sender: Any?) { activeController?.findNext(sender) }
    @objc func findPrevious(_ sender: Any?) { activeController?.findPrevious(sender) }
}

enum XeilAboutInfo {
    static func options(from info: [String: Any]?) -> [NSApplication.AboutPanelOptionKey: Any] {
        let version = nonEmpty(info?["CFBundleShortVersionString"] as? String) ?? "0.0.0"
        let commitSHA = nonEmpty(info?["XeilCommitSHA"] as? String) ?? "unknown"
        let buildDate = nonEmpty(info?["XeilBuildDate"] as? String) ?? "unknown"
        return [
            .applicationVersion: version,
            .version: commitSHA,
            .credits: creditsAttributedString(buildDate: buildDate, commitSHA: commitSHA),
        ]
    }

    static func creditsAttributedString(buildDate: String, commitSHA: String) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineSpacing = 3
        let labelAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: paragraph,
        ]
        let valueAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: paragraph,
        ]
        let text = NSMutableAttributedString(string: "Built: ", attributes: labelAttrs)
        text.append(NSAttributedString(string: "\(buildDate)\n", attributes: valueAttrs))
        text.append(NSAttributedString(string: "Commit: ", attributes: labelAttrs))
        text.append(NSAttributedString(string: commitSHA, attributes: valueAttrs))
        return text
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }
}
