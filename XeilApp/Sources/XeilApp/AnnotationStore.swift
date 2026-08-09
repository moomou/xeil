import Foundation
import PDFKit
import AppKit
import CryptoKit

/// Persists user-added highlights to a per-PDF JSON file under
/// `~/.xeil/annotations/<sha256>.json`. The key is the SHA-256 of the
/// PDF file contents, so renaming or moving the PDF preserves its
/// annotations and we never write sidecars next to the source file.
///
/// Legacy `<file>.xeil.json` sidecars next to the PDF are auto-migrated
/// on first load: the file is copied into the central store and the old
/// sidecar is removed.
final class AnnotationStore {

    struct Highlight: Codable {
        let page: Int            // 1-based
        // PDF user-space (lower-left origin, points).
        let x: Double; let y: Double; let w: Double; let h: Double
        let text: String
        let color: String        // #rrggbb
    }

    private(set) var all: [Highlight] = []

    func load(for pdfURL: URL) {
        all = []
        guard let side = sidecar(for: pdfURL) else { return }
        migrateLegacySidecarIfNeeded(pdfURL: pdfURL, into: side)
        if let data = try? Data(contentsOf: side),
           let decoded = try? JSONDecoder().decode([Highlight].self, from: data) {
            all = decoded
        }
    }

    func save(for pdfURL: URL) {
        guard let side = sidecar(for: pdfURL) else { return }
        try? FileManager.default.createDirectory(
            at: side.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(all) else { return }
        try? data.write(to: side, options: .atomic)
    }

    /// Apply previously-loaded highlights to a freshly-opened PDFDocument.
    func apply(to doc: PDFDocument) {
        for h in all {
            let idx = h.page - 1
            guard idx >= 0, idx < doc.pageCount, let page = doc.page(at: idx) else { continue }
            let rect = NSRect(x: h.x, y: h.y, width: h.w, height: h.h)
            let ann = PDFAnnotation(bounds: rect, forType: .highlight, withProperties: nil)
            ann.color = color(from: h.color)
            ann.contents = h.text
            ann.quadrilateralPoints = [
                NSValue(point: NSPoint(x: rect.minX, y: rect.maxY)),
                NSValue(point: NSPoint(x: rect.maxX, y: rect.maxY)),
                NSValue(point: NSPoint(x: rect.minX, y: rect.minY)),
                NSValue(point: NSPoint(x: rect.maxX, y: rect.minY)),
            ]
            page.addAnnotation(ann)
        }
    }

    /// Refresh `all` from the live PDFDocument so we persist whatever
    /// the user has interactively added/removed via PDFView.
    func snapshot(from doc: PDFDocument) {
        var fresh: [Highlight] = []
        for p in 0..<doc.pageCount {
            guard let page = doc.page(at: p) else { continue }
            for ann in page.annotations where ann.type == PDFAnnotationSubtype.highlight.rawValue {
                let r = ann.bounds
                fresh.append(Highlight(
                    page: p + 1,
                    x: Double(r.origin.x), y: Double(r.origin.y),
                    w: Double(r.size.width), h: Double(r.size.height),
                    text: ann.contents ?? "",
                    color: hex(ann.color)
                ))
            }
        }
        all = fresh
    }

    // MARK: -

    /// Returns `~/.xeil/annotations/<sha256>.json` for the given PDF,
    /// or `nil` if the file can't be hashed (e.g. missing/unreadable).
    private func sidecar(for pdfURL: URL) -> URL? {
        guard let digest = fileSHA256(at: pdfURL) else { return nil }
        return Self.storeRoot
            .appendingPathComponent("annotations", isDirectory: true)
            .appendingPathComponent("\(digest).json")
    }

    private static let storeRoot: URL = {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".xeil", isDirectory: true)
    }()

    private func fileSHA256(at url: URL) -> String? {
        guard let stream = InputStream(url: url) else { return nil }
        stream.open()
        defer { stream.close() }
        var hasher = SHA256()
        let bufSize = 1 << 20    // 1 MiB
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
            // Fall back to copy + best-effort unlink so we don't lose data
            // if the source/dest live on different volumes.
            if (try? fm.copyItem(at: legacy, to: newURL)) != nil {
                try? fm.removeItem(at: legacy)
            }
        }
    }

    private func color(from hex: String) -> NSColor {
        var s = hex
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else {
            return NSColor.systemYellow.withAlphaComponent(0.4)
        }
        let r = CGFloat((v >> 16) & 0xff) / 255
        let g = CGFloat((v >> 8) & 0xff) / 255
        let b = CGFloat(v & 0xff) / 255
        return NSColor(red: r, green: g, blue: b, alpha: 0.4)
    }

    private func hex(_ c: NSColor) -> String {
        guard let s = c.usingColorSpace(.sRGB) else { return "#ffeb3b" }
        let r = Int((s.redComponent * 255).rounded())
        let g = Int((s.greenComponent * 255).rounded())
        let b = Int((s.blueComponent * 255).rounded())
        return String(format: "#%02x%02x%02x", r, g, b)
    }
}
