#if XEIL_AI_GUIDE
import Foundation
import CryptoKit

// MARK: - AI Guided Reading — data model + on-disk cache
//
// This whole feature lives in the `AIGuide*` files and is deliberately
// decoupled from core Xeil: nothing here imports PDFViewController state and
// the model has no UIKit/AppKit dependency. See AGENTS.md §4 (AI Guided
// Reading).

/// A professor-style reading guide for one PDF, as returned by the model.
struct AIGuide: Codable, Equatable {
    let title: String
    let summary: String
    let points: [Point]

    struct Point: Codable, Equatable {
        /// 1-based page number the quote appears on.
        let page: Int
        /// Verbatim substring of the page text to highlight.
        let quote: String
        /// Short label for the panel card.
        let heading: String
        /// "key" | "important" | "note" — controls emphasis/color.
        let importance: String
        /// Plain-language explanation aimed at a ~15-year-old.
        let explanation: String
    }
    enum Importance: String {
        case key, important, note
        init(raw: String) {
            self = Importance(rawValue: raw.lowercased()) ?? .note
        }
    }
}

// MARK: - Cache

/// Caches guides on disk keyed by the PDF's content SHA-256, mirroring
/// `AnnotationStore`'s central-store convention (`~/.xeil/guides/<sha>-vN.json`).
/// Reopening an already-analyzed PDF is then instant and free. The schema
/// version in the filename means an analysis-quality overhaul (deeper prompt,
/// full-document coverage) auto-invalidates older, shallower cached guides.
enum AIGuideCache {

    /// Bump when the guide's content/quality contract changes so stale guides
    /// from an earlier pipeline are not served.
    static let schemaVersion = 3

    private static let root: URL = FileManager.default
        .homeDirectoryForCurrentUser
        .appendingPathComponent(".xeil", isDirectory: true)
        .appendingPathComponent("guides", isDirectory: true)

    private static func fileURL(sha: String) -> URL {
        root.appendingPathComponent("\(sha)-v\(schemaVersion).json")
    }

    static func load(sha: String) -> AIGuide? {
        guard let data = try? Data(contentsOf: fileURL(sha: sha)) else { return nil }
        return try? JSONDecoder().decode(AIGuide.self, from: data)
    }

    static func save(_ guide: AIGuide, sha: String) {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(guide) else { return }
        try? data.write(to: fileURL(sha: sha), options: .atomic)
    }

    /// Streaming SHA-256 of a file's bytes (handles large PDFs without
    /// loading the whole file into memory).
    static func fileSHA256(at url: URL) -> String? {
        guard let stream = InputStream(url: url) else { return nil }
        stream.open()
        defer { stream.close() }
        var hasher = SHA256()
        let bufSize = 1 << 20
        var buf = [UInt8](repeating: 0, count: bufSize)
        while stream.hasBytesAvailable {
            let n = buf.withUnsafeMutableBufferPointer {
                stream.read($0.baseAddress!, maxLength: bufSize)
            }
            if n < 0 { return nil }
            if n == 0 { break }
            hasher.update(data: Data(bytes: buf, count: n))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
#endif
