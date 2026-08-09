import AppKit

/// Captures Vimium keys before PDFKit's private document subviews can consume
/// them. Text editors are always bypassed so find and annotation entry retain
/// normal AppKit input behavior.
final class XeilWindow: NSWindow {
    var onVimKey: ((String) -> Bool)?

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown,
           !isEditingText,
           let key = VimKeyEventNormalizer.key(from: event),
           onVimKey?(key) == true {
            return
        }
        super.sendEvent(event)
    }

    private var isEditingText: Bool {
        guard let responder = firstResponder else { return false }
        return responder is NSText || responder is NSTextView || responder is NSTextField
    }
}
