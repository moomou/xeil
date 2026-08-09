import AppKit
import PDFKit

/// PDFView subclass that sends normalized, unmodified keystrokes to the
/// Vimium command handler. Overriding keyDown — rather than installing an
/// NSEvent local monitor — participates cleanly in AppKit's responder chain
/// and lets handled events terminate without triggering NSBeep.
///
/// The vim key handler is delegated back to `PDFViewController` via the
/// `onVimKey` closure. It returns `true` when it handled the key.
final class XeilPDFView: PDFView {
    /// Special keys use the constants on `VimKeyInterpreter`; printable keys
    /// are one-character strings with Shift preserved for case-sensitive
    /// mappings. Return true to swallow the event.
    var onVimKey: ((String) -> Bool)?

    override func keyDown(with event: NSEvent) {
        guard let handler = onVimKey else {
            super.keyDown(with: event)
            return
        }

        if let key = VimKeyEventNormalizer.key(from: event), handler(key) {
            return
        }
        super.keyDown(with: event)
    }

}

enum VimKeyEventNormalizer {
    static func key(from event: NSEvent) -> String? {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        if event.keyCode == 53 {
            return VimKeyInterpreter.escapeKey
        }
        if mods == [.control],
           event.charactersIgnoringModifiers == "[" {
            return VimKeyInterpreter.escapeKey
        }

        // Cmd/Ctrl/Option/fn remain available to app and system shortcuts.
        let disallowed: NSEvent.ModifierFlags = [.command, .control, .option, .function]
        guard mods.intersection(disallowed).isEmpty,
              var key = event.charactersIgnoringModifiers,
              key.count == 1 else { return nil }
        if key == "\u{7f}" {
            key = VimKeyInterpreter.backspaceKey
        } else if key == " ", mods.contains(.shift) {
            key = VimKeyInterpreter.shiftSpaceKey
        } else if key.rangeOfCharacter(from: .letters) != nil {
            key = mods.contains(.shift) ? key.uppercased() : key.lowercased()
        }
        return key
    }
}
