import AppKit
import Foundation
import PDFKit

/// Persists user annotations to a per-PDF JSON file under
/// `~/.xeil/annotations/<sha256>.json`. The key is the SHA-256 of the
/// PDF file contents (computed once per opened file and cached), so
/// renaming or moving the PDF preserves its annotations without writing
/// sidecars next to the source file.
///
/// Legacy `<file>.xeil.json` sidecars next to the PDF are auto-migrated
/// on first load: the file is copied into the central store and the old
/// sidecar is removed.
final class AnnotationStore {

    struct Entry: Codable, Equatable {
        let page: Int            // 1-based
        /// Annotation subtype without leading "/" ("Highlight", "Underline",
        /// "StrikeOut", "Text"). Optional for backwards compatibility with
        /// older highlight-only JSON files.
        let type: String?
        // PDF user-space (lower-left origin, points).
        let x: Double
        let y: Double
        let w: Double
        let h: Double
        let text: String
        let color: String        // #rrggbb
        /// Bounds-relative quadrilateral points flattened as [x0, y0, ...].
        /// Optional for backwards compatibility with earlier store entries.
        let quadPoints: [Double]?

        init(
            page: Int,
            type: String? = "Highlight",
            x: Double, y: Double, w: Double, h: Double,
            text: String,
            color: String,
            quadPoints: [Double]? = nil
        ) {
            self.page = page
            self.type = type
            self.x = x
            self.y = y
            self.w = w
            self.h = h
            self.text = text
            self.color = color
            self.quadPoints = quadPoints
        }
    }

    private(set) var all: [Entry] = []

    /// Cached sidecar path for the currently loaded PDF so repeated saves
    /// during annotation editing never re-hash the PDF file on disk.
    private var cachedURL: URL?
    private var cachedSidecar: URL?

    private let storeDirectory: URL

    init(storeDirectory: URL? = nil) {
        self.storeDirectory = storeDirectory ?? Self.defaultStoreDirectory
    }

    func load(for pdfURL: URL) {
        all = []
        guard let side = sidecar(for: pdfURL) else { return }
        migrateLegacySidecarIfNeeded(pdfURL: pdfURL, into: side)
        if let data = try? Data(contentsOf: side),
           let decoded = try? JSONDecoder().decode([Entry].self, from: data) {
            all = decoded
        }
    }

    func save(for pdfURL: URL) {
        guard let side = sidecar(for: pdfURL) else { return }
        if all.isEmpty && !FileManager.default.fileExists(atPath: side.path) {
            return
        }
        try? FileManager.default.createDirectory(
            at: side.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(all) else { return }
        try? data.write(to: side, options: .atomic)
    }

    /// Apply previously-loaded annotations to a freshly-opened PDFDocument,
    /// skipping entries that duplicate annotations already embedded in the PDF.
    func apply(to doc: PDFDocument) {
        for entry in all {
            let idx = entry.page - 1
            guard idx >= 0, idx < doc.pageCount, let page = doc.page(at: idx) else { continue }
            let kind = XeilAnnotationKind.normalizedType(entry.type ?? "Highlight")
            guard let subtype = Self.subtype(for: kind) else { continue }
            let rect = NSRect(x: entry.x, y: entry.y, width: entry.w, height: entry.h)
            let alreadyPresent = page.annotations.contains { existing in
                XeilAnnotationKind.normalizedType(of: existing) == kind
                    && (existing.contents ?? "") == entry.text
                    && abs(existing.bounds.origin.x - rect.origin.x) < 0.5
                    && abs(existing.bounds.origin.y - rect.origin.y) < 0.5
                    && abs(existing.bounds.size.width - rect.size.width) < 0.5
                    && abs(existing.bounds.size.height - rect.size.height) < 0.5
            }
            if alreadyPresent { continue }
            let ann = PDFAnnotation(bounds: rect, forType: subtype, withProperties: nil)
            let alpha: CGFloat = (kind == "Highlight") ? 0.4 : 1.0
            ann.color = color(from: entry.color, alpha: alpha)
            ann.contents = entry.text
            if kind == "Text" {
                ann.iconType = .note
            } else if let qp = entry.quadPoints, qp.count >= 8, qp.count % 8 == 0 {
                // Saved quadPoints are bounds-relative (matching PDFAnnotation's contract).
                ann.quadrilateralPoints = stride(from: 0, to: qp.count, by: 2).map { i in
                    NSValue(point: NSPoint(x: qp[i], y: qp[i + 1]))
                }
            }
            page.addAnnotation(ann)
        }
    }

    /// Refresh `all` from the live PDFDocument so we persist whatever
    /// the user has interactively added/removed via PDFView.
    func snapshot(from doc: PDFDocument) {
        var fresh: [Entry] = []
        for p in 0..<doc.pageCount {
            guard let page = doc.page(at: p) else { continue }
            for ann in page.annotations {
                let kind = XeilAnnotationKind.normalizedType(of: ann)
                guard XeilAnnotationKind.removableTypes.contains(kind) else { continue }
                let r = ann.bounds
                var quads: [Double]? = nil
                if kind != "Text", let pts = ann.quadrilateralPoints, pts.count >= 4 {
                    quads = pts.flatMap { [Double($0.pointValue.x), Double($0.pointValue.y)] }
                }
                fresh.append(Entry(
                    page: p + 1,
                    type: kind,
                    x: Double(r.origin.x), y: Double(r.origin.y),
                    w: Double(r.size.width), h: Double(r.size.height),
                    text: ann.contents ?? "",
                    color: hex(ann.color),
                    quadPoints: quads
                ))
            }
        }
        all = fresh
    }

    // MARK: -

    private static func subtype(for normalizedKind: String) -> PDFAnnotationSubtype? {
        switch normalizedKind {
        case "Highlight": return .highlight
        case "Underline": return .underline
        case "StrikeOut": return .strikeOut
        case "Text":      return .text
        default:          return nil
        }
    }

    /// Returns `<storeDirectory>/<sha256>.json` for the given PDF,
    /// caching the hash for the active URL.
    private func sidecar(for pdfURL: URL) -> URL? {
        if cachedURL == pdfURL, let cachedSidecar {
            return cachedSidecar
        }
        guard let digest = XeilFileHash.sha256(at: pdfURL) else { return nil }
        let url = storeDirectory.appendingPathComponent("\(digest).json")
        cachedURL = pdfURL
        cachedSidecar = url
        return url
    }

    private static let defaultStoreDirectory: URL = {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".xeil", isDirectory: true)
            .appendingPathComponent("annotations", isDirectory: true)
    }()

    /// One-shot migration: if a legacy `<file>.xeil.json` sits next to
    /// the PDF and the central store has no entry yet, move it in.
    private func migrateLegacySidecarIfNeeded(pdfURL: URL, into newURL: URL) {
        let fm = FileManager.default
        let legacy = pdfURL.deletingPathExtension()
            .appendingPathExtension("xeil.json")
        guard fm.fileExists(atPath: legacy.path),
              !fm.fileExists(atPath: newURL.path) else { return }
        try? fm.createDirectory(at: newURL.deletingLastPathComponent(),
                                withIntermediateDirectories: true)
        do {
            try fm.moveItem(at: legacy, to: newURL)
        } catch {
            if (try? fm.copyItem(at: legacy, to: newURL)) != nil {
                try? fm.removeItem(at: legacy)
            }
        }
    }

    private func color(from hex: String, alpha: CGFloat) -> NSColor {
        var s = hex
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else {
            return NSColor.systemYellow.withAlphaComponent(alpha)
        }
        let r = CGFloat((v >> 16) & 0xff) / 255
        let g = CGFloat((v >> 8) & 0xff) / 255
        let b = CGFloat(v & 0xff) / 255
        return NSColor(srgbRed: r, green: g, blue: b, alpha: alpha)
    }

    private func hex(_ c: NSColor) -> String {
        guard let s = c.usingColorSpace(.sRGB) else { return "#ffeb3b" }
        let r = Int((s.redComponent * 255).rounded())
        let g = Int((s.greenComponent * 255).rounded())
        let b = Int((s.blueComponent * 255).rounded())
        return String(format: "#%02x%02x%02x", r, g, b)
    }
}
