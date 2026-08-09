import Foundation
import PDFKit

/// Tells PDFDocument to instantiate our custom XeilPDFPage subclass
/// for every page. PDFKit asks `classForPage()` once per page load.
final class XeilPDFDocumentDelegate: NSObject, PDFDocumentDelegate {
    func classForPage() -> AnyClass { XeilPDFPage.self }
}
