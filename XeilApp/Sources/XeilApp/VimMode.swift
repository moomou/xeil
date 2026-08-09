import Foundation

enum VimCommand: Equatable {
    case scrollLeft
    case scrollDown
    case scrollUp
    case scrollRight
    case scrollHalfPageDown
    case scrollHalfPageUp
    case scrollFullPageDown
    case scrollFullPageUp
    case scrollToTop
    case scrollToBottom
    case scrollToLeft
    case scrollToRight
    case previousPage
    case nextPage
    case historyBack
    case historyForward
    case previousWindow
    case nextWindow
    case showFind
    case findNext
    case findPrevious
    case showLinkHints
    case reloadDocument
    case openDocument
    case copyDocumentURL
    case showHelp
    case cancel
}

enum VimKeyResult: Equatable {
    case command(VimCommand, count: Int)
    case pending(String)
    case ignored
}

/// Count-aware Vimium command queue. UI and PDF actions deliberately live
/// outside this type so key-sequence behavior can be tested independently.
struct VimKeyInterpreter {
    static let escapeKey = "<escape>"
    static let backspaceKey = "<backspace>"
    static let shiftSpaceKey = "<s-space>"

    private static let mappings: [String: VimCommand] = [
        "h": .scrollLeft,
        "j": .scrollDown,
        "k": .scrollUp,
        "l": .scrollRight,
        "d": .scrollHalfPageDown,
        "u": .scrollHalfPageUp,
        " ": .scrollFullPageDown,
        shiftSpaceKey: .scrollFullPageUp,
        "gg": .scrollToTop,
        "G": .scrollToBottom,
        "zH": .scrollToLeft,
        "zL": .scrollToRight,
        "[[": .previousPage,
        "]]": .nextPage,
        "H": .historyBack,
        "L": .historyForward,
        "J": .previousWindow,
        "K": .nextWindow,
        "gT": .previousWindow,
        "gt": .nextWindow,
        "/": .showFind,
        "n": .findNext,
        "N": .findPrevious,
        "f": .showLinkHints,
        "r": .reloadDocument,
        "o": .openDocument,
        "yy": .copyDocumentURL,
        "?": .showHelp,
    ]

    private static let prefixes: Set<String> = {
        var prefixes = Set<String>()
        for mapping in mappings.keys where mapping.count > 1 && !mapping.hasPrefix("<") {
            var prefix = ""
            for character in mapping.dropLast() {
                prefix.append(character)
                prefixes.insert(prefix)
            }
        }
        return prefixes
    }()

    private var countDigits = ""
    private var sequence = ""

    mutating func feed(_ key: String) -> VimKeyResult {
        if key == Self.escapeKey {
            reset()
            return .command(.cancel, count: 1)
        }

        if sequence.isEmpty, key.count == 1, let digit = key.first, digit.isNumber {
            if digit == "0", countDigits.isEmpty {
                return .ignored
            }
            countDigits.append(digit)
            return .pending(display)
        }

        let candidate = sequence + key
        if let command = Self.mappings[candidate] {
            let count = repetitionCount
            reset()
            return .command(command, count: count)
        }
        if Self.prefixes.contains(candidate) {
            sequence = candidate
            return .pending(display)
        }

        // If a queued prefix was mistyped, treat this key as a fresh command.
        // This makes "gj" behave like "j" instead of eating the useful key.
        if !sequence.isEmpty {
            sequence = ""
            if let command = Self.mappings[key] {
                let count = repetitionCount
                reset()
                return .command(command, count: count)
            }
            if Self.prefixes.contains(key) {
                sequence = key
                return .pending(display)
            }
        }

        reset()
        return .ignored
    }

    mutating func reset() {
        countDigits = ""
        sequence = ""
    }

    private var display: String {
        countDigits + sequence
    }

    private var repetitionCount: Int {
        guard !countDigits.isEmpty else { return 1 }
        return min(10_000, max(1, Int(countDigits) ?? 10_000))
    }
}

enum VimLinkHintLabels {
    /// Vimium's default alphabet puts home-row characters first.
    private static let alphabet = Array("sadfjklewcmpgh")

    static func make(count: Int) -> [String] {
        guard count > 0 else { return [] }
        let base = alphabet.count
        var width = 1
        var capacity = base
        while capacity < count {
            width += 1
            capacity *= base
        }

        return (0..<count).map { index in
            var value = index
            var characters = Array(repeating: alphabet[0], count: width)
            for position in stride(from: width - 1, through: 0, by: -1) {
                characters[position] = alphabet[value % base]
                value /= base
            }
            return String(characters)
        }
    }
}
