import AppKit
import Darwin
import ObjectiveC
import PDFKit
import Quartz

private var originalAnnotationDisplayKey: UInt8 = 0
private var documentDarkModeKey: UInt8 = 0
private var pageImageRectCacheKey: UInt8 = 0

/// Shared PDFKit annotation subtype helpers. PDFAnnotationSubtype.rawValue
/// carries a leading "/" ("/Highlight"), whereas PDFAnnotation.type omits it
/// ("Highlight"). Normalizing in one place avoids subtype-comparison bugs.
enum XeilAnnotationKind {
    static let removableTypes: Set<String> = ["Highlight", "Underline", "StrikeOut", "Text"]
    static let markupTypes: Set<String> = ["Highlight", "Underline", "StrikeOut"]

    static func normalizedType(of annotation: PDFAnnotation) -> String {
        normalizedType(annotation.type)
    }

    static func normalizedType(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return "" }
        return raw.hasPrefix("/") ? String(raw.dropFirst()) : raw
    }

    static func isRemovable(_ annotation: PDFAnnotation) -> Bool {
        removableTypes.contains(normalizedType(of: annotation))
    }

    static func isMarkup(_ annotation: PDFAnnotation) -> Bool {
        markupTypes.contains(normalizedType(of: annotation))
    }
}

/// Custom PDFPage that delivers a crisp, vector-preserving dark mode that
/// keeps every raster image (photographs *and* figures) in its original
/// colors.
///
/// Approach (no per-pixel CPU work, no rasterization → text stays crisp
/// at any zoom level):
///
///   1. Paint opaque white paper across the active display box before
///      calling `super.draw(with:to:)` so PDFs with transparent/unpainted
///      backgrounds invert cleanly to black instead of staying white.
///   2. Let the superclass draw the page normally into the destination
///      context (PDFKit applies `transform(for: box)` internally for
///      rotated and cropped pages).
///   3. Find every raster Image XObject and inline image by scanning the
///      page's content stream with CGPDFScanner, tracking the CTM, the
///      active clipping path, and Form XObject `/BBox` clips, then collapse
///      those rects into a non-overlapping, vertically coalesced cover.
///   4. Concatenate `transform(for: box)` so our page-user-space rects align
///      exactly with `super.draw` on rotated/cropped pages, clip to
///      (page ∖ image-union) via even-odd, and apply a *single* `.difference`
///      white fill.
///
/// Image rects are cached per page via Obj-C associated objects (zero Swift
/// instance properties — see AGENTS.md §5.2) and persist across dark-mode
/// toggles without pointer-reuse collisions.
final class XeilPDFPage: PDFPage {

    /// Fallback flag for standalone pages without an owning PDFDocument.
    /// Open windows store dark mode per PDFDocument via `setDarkMode(_:for:)`
    /// so multiple windows stay independent and PDF export can temporarily
    /// disable dark mode without affecting other windows.
    static var darkMode: Bool = false

    private static let whiteColor = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
    private static let cacheAssocLock = NSLock()

    private final class PageImageRectCache: NSObject {
        let scanLock = NSLock()
        var rectsByBox: [Int: [CGRect]] = [:]
    }

    static func setDarkMode(_ enabled: Bool, for document: PDFDocument?) {
        guard let document else { return }
        objc_setAssociatedObject(
            document,
            &documentDarkModeKey,
            NSNumber(value: enabled),
            .OBJC_ASSOCIATION_RETAIN_NONATOMIC
        )
    }

    static func isDarkMode(for document: PDFDocument?) -> Bool {
        if let document,
           let value = objc_getAssociatedObject(document, &documentDarkModeKey) as? NSNumber {
            return value.boolValue
        }
        return darkMode
    }

    /// Suppress PDFKit's light-paper markup pass while dark mode is active.
    /// The original visibility is attached to each annotation so hidden source
    /// annotations stay hidden and light mode/export can restore the PDF state.
    static func configureAnnotationAppearance(in document: PDFDocument?, darkMode: Bool) {
        guard let document else { return }
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index) else { continue }
            for annotation in page.annotations {
                configureAnnotationAppearance(annotation, darkMode: darkMode)
            }
        }
    }

    static func configureAnnotationAppearance(_ annotation: PDFAnnotation, darkMode: Bool) {
        guard XeilAnnotationKind.isMarkup(annotation) else { return }
        if darkMode {
            if originalDisplayValue(for: annotation) == nil {
                objc_setAssociatedObject(
                    annotation,
                    &originalAnnotationDisplayKey,
                    NSNumber(value: annotation.shouldDisplay),
                    .OBJC_ASSOCIATION_RETAIN_NONATOMIC
                )
            }
            annotation.shouldDisplay = false
        } else if let original = originalDisplayValue(for: annotation) {
            annotation.shouldDisplay = original.boolValue
            objc_setAssociatedObject(
                annotation,
                &originalAnnotationDisplayKey,
                nil,
                .OBJC_ASSOCIATION_RETAIN_NONATOMIC
            )
        }
    }

    /// Returns whether `annotation` is currently visible to the user (counting
    /// markup hidden from PDFKit's native pass only so the dark overlay can
    /// render it). Needed by hit-testing because `PDFPage.annotation(at:)`
    /// skips annotations with `shouldDisplay == false`.
    static func isUserVisible(_ annotation: PDFAnnotation, darkMode: Bool) -> Bool {
        if annotation.shouldDisplay { return true }
        guard darkMode, XeilAnnotationKind.isMarkup(annotation),
              let original = originalDisplayValue(for: annotation) else {
            return false
        }
        return original.boolValue
    }

    override func draw(with box: PDFDisplayBox, to context: CGContext) {
        guard Self.isDarkMode(for: document) else {
            super.draw(with: box, to: context)
            return
        }

        let rawBounds = self.bounds(for: box)
        let pageTransform = self.transform(for: box)

        // 1. Ensure opaque white paper across the display box so PDFs with
        //    unpainted/transparent backgrounds invert to pure black rather
        //    than white under `.difference`.
        context.saveGState()
        context.concatenate(pageTransform)
        context.setFillColor(Self.whiteColor)
        context.fill(rawBounds)
        context.restoreGState()

        // 2. Draw page normally (vector-crisp; PDFKit applies pageTransform).
        super.draw(with: box, to: context)

        // 3. Invert exactly once everywhere EXCEPT raster image regions.
        //    Concatenating `pageTransform` puts `context` into the page's raw
        //    PDF user space — the exact coordinate space of `rawBounds` and
        //    `PDFImageRectScanner` — so rotated and cropped pages align
        //    pixel-for-pixel, and `boundingBoxOfClipPath` filters to just the
        //    current tile's holes.
        let rects = imageRects(for: box, pageBounds: rawBounds)
        context.saveGState()
        context.concatenate(pageTransform)
        context.setBlendMode(.difference)
        context.setFillColor(Self.whiteColor)
        let tileRects = imageRectsIntersecting(context.boundingBoxOfClipPath, in: rects)
        if tileRects.isEmpty {
            context.fill(rawBounds)
        } else {
            context.beginPath()
            context.addRect(rawBounds)
            for r in tileRects { context.addRect(r) }
            context.clip(using: .evenOdd)
            context.fill(rawBounds)
        }
        context.restoreGState()
    }

    /// True if this page has at least one dark-mode markup annotation to draw.
    var hasDarkModeMarkup: Bool {
        for annotation in annotations {
            guard let original = Self.originalDisplayValue(for: annotation),
                  original.boolValue,
                  XeilAnnotationKind.isMarkup(annotation) else { continue }
            return true
        }
        return false
    }

    /// PDFKit's highlight renderer uses a multiply-style treatment designed
    /// for white paper. On an inverted black page it colors only the white
    /// glyphs and leaves no visible highlight band; its thin blue underline
    /// is similarly low-contrast. AnnotationMarkupOverlayView invokes this
    /// renderer with a page-to-overlay transform for live dark-aware markup.
    func drawDarkModeAnnotations(to context: CGContext, visiblePageRect: CGRect? = nil) {
        for annotation in annotations {
            guard let original = Self.originalDisplayValue(for: annotation),
                  original.boolValue else {
                continue
            }
            if let visiblePageRect,
               !annotation.bounds.insetBy(dx: -8, dy: -8).intersects(visiblePageRect) {
                continue
            }
            switch XeilAnnotationKind.normalizedType(of: annotation) {
            case "Highlight":
                drawDarkHighlight(annotation, to: context)
            case "Underline":
                drawDarkMarkupLine(annotation, strikeOut: false, to: context)
            case "StrikeOut":
                drawDarkMarkupLine(annotation, strikeOut: true, to: context)
            default:
                break
            }
        }
    }

    private static func originalDisplayValue(for annotation: PDFAnnotation) -> NSNumber? {
        objc_getAssociatedObject(annotation, &originalAnnotationDisplayKey) as? NSNumber
    }

    private func drawDarkHighlight(_ annotation: PDFAnnotation, to context: CGContext) {
        let color = darkMarkupColor(annotation.color, minimumBrightness: 0.85, minimumLuminance: 0.42)
            .withAlphaComponent(0.38)

        context.saveGState()
        context.setBlendMode(.screen)
        context.setFillColor(color.cgColor)
        for sourceQuad in markupQuads(for: annotation) {
            let quad = expandedHighlightQuad(sourceQuad)
            context.beginPath()
            context.move(to: quad.upperLeft)
            context.addLine(to: quad.upperRight)
            context.addLine(to: quad.lowerRight)
            context.addLine(to: quad.lowerLeft)
            context.closePath()
            context.fillPath()
        }
        context.restoreGState()
    }

    private func expandedHighlightQuad(_ quad: MarkupQuad) -> MarkupQuad {
        let topMidpoint = midpoint(quad.upperLeft, quad.upperRight)
        let bottomMidpoint = midpoint(quad.lowerLeft, quad.lowerRight)
        let leftMidpoint = midpoint(quad.upperLeft, quad.lowerLeft)
        let rightMidpoint = midpoint(quad.upperRight, quad.lowerRight)
        let normal = unitVector(from: bottomMidpoint, to: topMidpoint, fallback: CGPoint(x: 0, y: 1))
        let tangent = unitVector(from: leftMidpoint, to: rightMidpoint, fallback: CGPoint(x: 1, y: 0))
        let lineHeight = hypot(
            topMidpoint.x - bottomMidpoint.x,
            topMidpoint.y - bottomMidpoint.y
        )
        let verticalPadding = max(1.0, min(3.0, lineHeight * 0.14))
        let horizontalPadding: CGFloat = 1.0

        func offset(_ point: CGPoint, normalScale: CGFloat, tangentScale: CGFloat) -> CGPoint {
            CGPoint(
                x: point.x + normal.x * normalScale + tangent.x * tangentScale,
                y: point.y + normal.y * normalScale + tangent.y * tangentScale
            )
        }
        return MarkupQuad(
            upperLeft: offset(
                quad.upperLeft,
                normalScale: verticalPadding,
                tangentScale: -horizontalPadding
            ),
            upperRight: offset(
                quad.upperRight,
                normalScale: verticalPadding,
                tangentScale: horizontalPadding
            ),
            lowerLeft: offset(
                quad.lowerLeft,
                normalScale: -verticalPadding,
                tangentScale: -horizontalPadding
            ),
            lowerRight: offset(
                quad.lowerRight,
                normalScale: -verticalPadding,
                tangentScale: horizontalPadding
            )
        )
    }

    private func drawDarkMarkupLine(
        _ annotation: PDFAnnotation,
        strikeOut: Bool,
        to context: CGContext
    ) {
        let color = darkMarkupColor(annotation.color, minimumBrightness: 0.92, minimumLuminance: 0.48)
        let quads = markupQuads(for: annotation)

        context.saveGState()
        context.setBlendMode(.normal)
        context.setStrokeColor(color.cgColor)
        context.setLineCap(.round)
        for quad in quads {
            let lineHeight = hypot(
                quad.upperLeft.x - quad.lowerLeft.x,
                quad.upperLeft.y - quad.lowerLeft.y
            )
            context.setLineWidth(min(2.2, max(1.0, lineHeight * 0.11)))
            let start: CGPoint
            let end: CGPoint
            if strikeOut {
                start = midpoint(quad.upperLeft, quad.lowerLeft)
                end = midpoint(quad.upperRight, quad.lowerRight)
            } else {
                start = quad.lowerLeft
                end = quad.lowerRight
            }
            context.move(to: start)
            context.addLine(to: end)
            context.strokePath()
        }
        context.restoreGState()
    }

    struct MarkupQuad {
        let upperLeft: CGPoint
        let upperRight: CGPoint
        let lowerLeft: CGPoint
        let lowerRight: CGPoint
    }

    /// Extracts normalized [UL, UR, LL, LR] quads in PDF page coordinates,
    /// fixing cyclic ([UL, UR, LR, LL]) and bottom-first ([LL, LR, UL, UR])
    /// point orders emitted by some external PDF writers.
    static func normalizedQuad(_ p0: CGPoint, _ p1: CGPoint, _ p2: CGPoint, _ p3: CGPoint) -> MarkupQuad {
        var a = p0, b = p1, c = p2, d = p3
        let topDx = b.x - a.x, topDy = b.y - a.y
        let botDx = d.x - c.x, botDy = d.y - c.y
        if topDx * botDx + topDy * botDy < 0 {
            swap(&c, &d)
        }
        // In right-handed PDF user space, (UR - UL) × (LL - UL) is negative
        // regardless of text rotation angle; positive means top/bottom flipped.
        let cross = (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)
        if cross > 0 {
            swap(&a, &c)
            swap(&b, &d)
        }
        return MarkupQuad(upperLeft: a, upperRight: b, lowerLeft: c, lowerRight: d)
    }

    private func markupQuads(for annotation: PDFAnnotation) -> [MarkupQuad] {
        let points = annotation.quadrilateralPoints ?? []
        if points.count >= 4 {
            let origin = annotation.bounds.origin
            return stride(from: 0, through: points.count - 4, by: 4).map { index in
                func pagePoint(_ value: NSValue) -> CGPoint {
                    let point = value.pointValue
                    return CGPoint(x: origin.x + point.x, y: origin.y + point.y)
                }
                return Self.normalizedQuad(
                    pagePoint(points[index]),
                    pagePoint(points[index + 1]),
                    pagePoint(points[index + 2]),
                    pagePoint(points[index + 3])
                )
            }
        }

        let bounds = annotation.bounds.standardized
        return [MarkupQuad(
            upperLeft: CGPoint(x: bounds.minX, y: bounds.maxY),
            upperRight: CGPoint(x: bounds.maxX, y: bounds.maxY),
            lowerLeft: CGPoint(x: bounds.minX, y: bounds.minY),
            lowerRight: CGPoint(x: bounds.maxX, y: bounds.minY)
        )]
    }

    /// Lifts dark or low-luminance annotation colors (e.g. navy blue, dark
    /// purple, or black from external PDFs) so they stay legible on pure black.
    private func darkMarkupColor(
        _ color: NSColor,
        minimumBrightness: CGFloat,
        minimumLuminance: CGFloat
    ) -> NSColor {
        let resolved = color.usingColorSpace(.sRGB) ?? color
        var hue: CGFloat = 0
        var saturation: CGFloat = 0
        var brightness: CGFloat = 0
        var alpha: CGFloat = 1
        resolved.getHue(
            &hue,
            saturation: &saturation,
            brightness: &brightness,
            alpha: &alpha
        )
        let lifted = NSColor(
            hue: hue,
            saturation: saturation,
            brightness: max(brightness, minimumBrightness),
            alpha: max(alpha, 0.9)
        ).usingColorSpace(.sRGB) ?? resolved

        let lum = 0.2126 * lifted.redComponent
                + 0.7152 * lifted.greenComponent
                + 0.0722 * lifted.blueComponent
        if lum < minimumLuminance, lum < 0.999 {
            let blend = min(0.65, (minimumLuminance - lum) / (1.0 - lum))
            if let softened = lifted.blended(withFraction: blend, of: .white) {
                return softened.withAlphaComponent(max(alpha, 0.9))
            }
        }
        return lifted
    }

    private func midpoint(_ lhs: CGPoint, _ rhs: CGPoint) -> CGPoint {
        CGPoint(x: (lhs.x + rhs.x) * 0.5, y: (lhs.y + rhs.y) * 0.5)
    }

    private func unitVector(from start: CGPoint, to end: CGPoint, fallback: CGPoint) -> CGPoint {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let length = hypot(dx, dy)
        guard length > 0.001 else { return fallback }
        return CGPoint(x: dx / length, y: dy / length)
    }

    /// Subset of `rects` overlapping the current tile (`clipBox`). When the
    /// clip is absent/unbounded we conservatively keep every rect.
    private func imageRectsIntersecting(_ clipBox: CGRect, in rects: [CGRect]) -> [CGRect] {
        if rects.isEmpty { return [] }
        if clipBox.isNull || clipBox.isInfinite { return rects }
        return rects.filter { $0.intersects(clipBox) }
    }

    private func pageImageRectCache() -> PageImageRectCache {
        Self.cacheAssocLock.lock()
        defer { Self.cacheAssocLock.unlock() }
        if let existing = objc_getAssociatedObject(self, &pageImageRectCacheKey) as? PageImageRectCache {
            return existing
        }
        let created = PageImageRectCache()
        objc_setAssociatedObject(
            self,
            &pageImageRectCacheKey,
            created,
            .OBJC_ASSOCIATION_RETAIN_NONATOMIC
        )
        return created
    }

    /// Returns a non-overlapping cover of every raster image painted by this
    /// page (trimmed to its visible/clipped region), in raw PDF user space.
    /// Deduplicates concurrent tile renders on the same page.
    func imageRects(for box: PDFDisplayBox, pageBounds: CGRect) -> [CGRect] {
        let entry = pageImageRectCache()
        entry.scanLock.lock()
        defer { entry.scanLock.unlock() }
        if let cached = entry.rectsByBox[box.rawValue] {
            return cached
        }
        guard let cgPage = self.pageRef else { return [] }
        let raw = PDFImageRectScanner(page: cgPage).scan(pageBounds: pageBounds)
        entry.rectsByBox[box.rawValue] = raw
        return raw
    }
}

// MARK: - CGPDFScanner-based image rect extraction

/// Walks the page's content stream, tracks the CTM, the active clipping path,
/// and Form XObject `/BBox` clips, and records the visible bounding rect (in
/// default user space) of every raster Image XObject (`Do`) and inline image
/// (`BI ... EI`). Recurses into Form XObjects with cycle/depth protection.
final class PDFImageRectScanner {
    private static let maxFormDepth = 16
    private static let maxFormVisits = 256

    private let page: CGPDFPage
    private var rects: [CGRect] = []
    private var ctmStack: [CGAffineTransform] = [.identity]
    /// Active clip bounding box (in default user space) per graphics-state
    /// level, kept in lock-step with `ctmStack` via `q`/`Q`. `.infinite`
    /// means "no clip".
    private var clipStack: [CGRect] = [.infinite]

    /// Bounding box (default user space) of the path currently being built,
    /// tracked as 4 scalars to avoid per-point CGRect allocations/unions.
    private var hasPathPoints = false
    private var pathMinX: CGFloat = 0
    private var pathMinY: CGFloat = 0
    private var pathMaxX: CGFloat = 0
    private var pathMaxY: CGFloat = 0
    /// Set by `W`/`W*`; committed on the next path-painting operator.
    private var pendingClip = false

    /// Active Form XObject recursion stack (pointer addresses) so cycles are
    /// broken while repeated draws of the same Form XObject still get scanned.
    private var activeForms: Set<UInt> = []
    private var formVisits = 0

    /// Stateless operator table created once and shared across all pages/forms.
    private static let operatorTable: CGPDFOperatorTableRef = {
        let ops = CGPDFOperatorTableCreate()!
        installOperators(ops)
        return ops
    }()

    init(page: CGPDFPage) { self.page = page }

    func scan(pageBounds: CGRect? = nil) -> [CGRect] {
        rects.removeAll(keepingCapacity: true)
        ctmStack = [.identity]
        clipStack = [.infinite]
        resetPath()
        activeForms.removeAll(keepingCapacity: true)
        formVisits = 0

        let stream = CGPDFContentStreamCreateWithPage(page)
        defer { CGPDFContentStreamRelease(stream) }
        scanContentStream(stream, resources: Self.inheritedResources(for: page))

        let bounds = pageBounds ?? page.getBoxRect(.mediaBox)
        return Self.disjointCover(Self.filterRects(rects, pageBounds: bounds))
    }

    /// Walks the page dictionary and its `/Parent` `/Pages` ancestors to find
    /// an inheritable `/Resources` dictionary (ISO 32000-1 §7.7.3.4).
    private static func inheritedResources(for page: CGPDFPage) -> CGPDFDictionaryRef? {
        var node = page.dictionary
        var depth = 0
        while let dict = node, depth < 32 {
            var res: CGPDFDictionaryRef? = nil
            if CGPDFDictionaryGetDictionary(dict, "Resources", &res), let res {
                return res
            }
            var parent: CGPDFDictionaryRef? = nil
            guard CGPDFDictionaryGetDictionary(dict, "Parent", &parent) else { break }
            node = parent
            depth += 1
        }
        return nil
    }

    // MARK: path / clip helpers

    @inline(__always)
    fileprivate func resetPath() {
        hasPathPoints = false
        pendingClip = false
    }

    /// Adds a point (in current user space) to the path bounding box,
    /// transformed into default user space by the current CTM.
    @inline(__always)
    fileprivate func addPathPoint(_ x: CGFloat, _ y: CGFloat) {
        let m = ctmStack.last ?? .identity
        let px = m.a * x + m.c * y + m.tx
        let py = m.b * x + m.d * y + m.ty
        if !hasPathPoints {
            pathMinX = px; pathMaxX = px
            pathMinY = py; pathMaxY = py
            hasPathPoints = true
        } else {
            if px < pathMinX { pathMinX = px }
            if px > pathMaxX { pathMaxX = px }
            if py < pathMinY { pathMinY = py }
            if py > pathMaxY { pathMaxY = py }
        }
    }

    /// Ends the current path. If a clip was pending (`W`/`W*`) and the path
    /// had points, intersect the current clip with the path's bounding box.
    @inline(__always)
    fileprivate func endPath() {
        if pendingClip && hasPathPoints {
            let bbox = CGRect(
                x: pathMinX,
                y: pathMinY,
                width: pathMaxX - pathMinX,
                height: pathMaxY - pathMinY
            )
            let i = clipStack.count - 1
            clipStack[i] = clipStack[i].intersection(bbox)
        }
        resetPath()
    }

    fileprivate func recordImage(dictionary dict: CGPDFDictionaryRef, inline: Bool) {
        var isMask: CGPDFBoolean = 0
        if inline {
            if !CGPDFDictionaryGetBoolean(dict, "IM", &isMask) {
                CGPDFDictionaryGetBoolean(dict, "ImageMask", &isMask)
            }
        } else {
            CGPDFDictionaryGetBoolean(dict, "ImageMask", &isMask)
        }
        if isMask != 0 { return }

        var w: CGPDFInteger = 0
        var h: CGPDFInteger = 0
        if inline {
            if !CGPDFDictionaryGetInteger(dict, "W", &w) {
                CGPDFDictionaryGetInteger(dict, "Width", &w)
            }
            if !CGPDFDictionaryGetInteger(dict, "H", &h) {
                CGPDFDictionaryGetInteger(dict, "Height", &h)
            }
        } else {
            CGPDFDictionaryGetInteger(dict, "Width", &w)
            CGPDFDictionaryGetInteger(dict, "Height", &h)
        }
        if w < 32 || h < 32 { return }

        let ctm = ctmStack.last ?? .identity
        var mapped = CGRect(x: 0, y: 0, width: 1, height: 1).applying(ctm).standardized
        let clip = clipStack.last ?? .infinite
        if !clip.isInfinite {
            mapped = mapped.intersection(clip)
            if mapped.isNull || mapped.isEmpty { return }
        }
        rects.append(mapped)
    }

    // MARK: streaming

    private func scanContentStream(_ stream: CGPDFContentStreamRef, resources: CGPDFDictionaryRef?) {
        let state = ScannerState(scanner: self, stream: stream, resources: resources)
        let unmanaged = Unmanaged.passUnretained(state)
        let cgScanner = CGPDFScannerCreate(stream, Self.operatorTable, unmanaged.toOpaque())
        CGPDFScannerScan(cgScanner)
        CGPDFScannerRelease(cgScanner)
    }

    fileprivate func scanForm(
        stream xoStream: CGPDFStreamRef,
        dictionary dict: CGPDFDictionaryRef,
        parentStream: CGPDFContentStreamRef,
        parentResources: CGPDFDictionaryRef?
    ) {
        let token = UInt(bitPattern: Int(bitPattern: xoStream))
        guard !activeForms.contains(token),
              activeForms.count < Self.maxFormDepth,
              formVisits < Self.maxFormVisits else { return }

        activeForms.insert(token)
        formVisits += 1
        defer { activeForms.remove(token) }

        var formMatrix = CGAffineTransform.identity
        var mArr: CGPDFArrayRef? = nil
        if CGPDFDictionaryGetArray(dict, "Matrix", &mArr), let arr = mArr,
           CGPDFArrayGetCount(arr) == 6 {
            var v0: CGPDFReal = 1, v1: CGPDFReal = 0, v2: CGPDFReal = 0
            var v3: CGPDFReal = 1, v4: CGPDFReal = 0, v5: CGPDFReal = 0
            CGPDFArrayGetNumber(arr, 0, &v0)
            CGPDFArrayGetNumber(arr, 1, &v1)
            CGPDFArrayGetNumber(arr, 2, &v2)
            CGPDFArrayGetNumber(arr, 3, &v3)
            CGPDFArrayGetNumber(arr, 4, &v4)
            CGPDFArrayGetNumber(arr, 5, &v5)
            formMatrix = CGAffineTransform(
                a: CGFloat(v0), b: CGFloat(v1),
                c: CGFloat(v2), d: CGFloat(v3),
                tx: CGFloat(v4), ty: CGFloat(v5)
            )
        }

        let parentCTM = ctmStack.last ?? .identity
        let formCTM = formMatrix.concatenating(parentCTM)
        var formClip = clipStack.last ?? .infinite

        // ISO 32000-1 §8.10.2: every Form XObject is clipped to its /BBox
        // in Form coordinate space before executing its stream.
        var bboxArr: CGPDFArrayRef? = nil
        if CGPDFDictionaryGetArray(dict, "BBox", &bboxArr), let arr = bboxArr,
           CGPDFArrayGetCount(arr) == 4 {
            var x0: CGPDFReal = 0, y0: CGPDFReal = 0
            var x1: CGPDFReal = 0, y1: CGPDFReal = 0
            if CGPDFArrayGetNumber(arr, 0, &x0),
               CGPDFArrayGetNumber(arr, 1, &y0),
               CGPDFArrayGetNumber(arr, 2, &x1),
               CGPDFArrayGetNumber(arr, 3, &y1) {
                let rawBBox = CGRect(
                    x: min(CGFloat(x0), CGFloat(x1)),
                    y: min(CGFloat(y0), CGFloat(y1)),
                    width: abs(CGFloat(x1 - x0)),
                    height: abs(CGFloat(y1 - y0))
                )
                if !rawBBox.isEmpty {
                    let mappedBBox = rawBBox.applying(formCTM).standardized
                    formClip = formClip.isInfinite ? mappedBBox : formClip.intersection(mappedBBox)
                    if formClip.isNull || formClip.isEmpty { return }
                }
            }
        }

        var formRes: CGPDFDictionaryRef? = nil
        CGPDFDictionaryGetDictionary(dict, "Resources", &formRes)
        guard let effectiveRes = formRes ?? parentResources else { return }

        // Isolate stack depth and path state so unbalanced q/Q or paths
        // inside a Form XObject never corrupt the enclosing stream.
        let savedDepth = ctmStack.count
        let savedHasPath = hasPathPoints
        let savedPath = (pathMinX, pathMinY, pathMaxX, pathMaxY)
        let savedPendingClip = pendingClip

        ctmStack.append(formCTM)
        clipStack.append(formClip)
        resetPath()

        let formStream = CGPDFContentStreamCreateWithStream(xoStream, effectiveRes, parentStream)
        scanContentStream(formStream, resources: effectiveRes)
        CGPDFContentStreamRelease(formStream)

        if ctmStack.count > savedDepth { ctmStack.removeLast(ctmStack.count - savedDepth) }
        if clipStack.count > savedDepth { clipStack.removeLast(clipStack.count - savedDepth) }
        hasPathPoints = savedHasPath
        (pathMinX, pathMinY, pathMaxX, pathMaxY) = savedPath
        pendingClip = savedPendingClip
    }

    private static func installOperators(_ ops: CGPDFOperatorTableRef) {
        // q — save CTM + clip
        CGPDFOperatorTableSetCallback(ops, "q") { _, info in
            let sc = Unmanaged<ScannerState>.fromOpaque(info!).takeUnretainedValue().scanner
            sc.ctmStack.append(sc.ctmStack.last ?? .identity)
            sc.clipStack.append(sc.clipStack.last ?? .infinite)
        }
        // Q — restore CTM + clip
        CGPDFOperatorTableSetCallback(ops, "Q") { _, info in
            let sc = Unmanaged<ScannerState>.fromOpaque(info!).takeUnretainedValue().scanner
            if sc.ctmStack.count > 1 { sc.ctmStack.removeLast() }
            if sc.clipStack.count > 1 { sc.clipStack.removeLast() }
        }
        // cm — concat matrix: a b c d e f cm
        CGPDFOperatorTableSetCallback(ops, "cm") { scanner, info in
            guard let (a, b, c, d, tx, ty) = PDFImageRectScanner.pop6(scanner) else { return }
            let sc = Unmanaged<ScannerState>.fromOpaque(info!).takeUnretainedValue().scanner
            let m = CGAffineTransform(a: a, b: b, c: c, d: d, tx: tx, ty: ty)
            let lastIdx = sc.ctmStack.count - 1
            sc.ctmStack[lastIdx] = m.concatenating(sc.ctmStack[lastIdx])
        }

        // Path construction — accumulate the path bounding box with zero heap allocs.
        let add2: CGPDFOperatorCallback = { scanner, info in
            guard let (x, y) = PDFImageRectScanner.pop2(scanner) else { return }
            Unmanaged<ScannerState>.fromOpaque(info!).takeUnretainedValue().scanner
                .addPathPoint(x, y)
        }
        CGPDFOperatorTableSetCallback(ops, "m", add2)
        CGPDFOperatorTableSetCallback(ops, "l", add2)

        CGPDFOperatorTableSetCallback(ops, "c") { scanner, info in
            guard let (x1, y1, x2, y2, x3, y3) = PDFImageRectScanner.pop6(scanner) else { return }
            let sc = Unmanaged<ScannerState>.fromOpaque(info!).takeUnretainedValue().scanner
            sc.addPathPoint(x1, y1); sc.addPathPoint(x2, y2); sc.addPathPoint(x3, y3)
        }
        let add4: CGPDFOperatorCallback = { scanner, info in
            guard let (x1, y1, x2, y2) = PDFImageRectScanner.pop4(scanner) else { return }
            let sc = Unmanaged<ScannerState>.fromOpaque(info!).takeUnretainedValue().scanner
            sc.addPathPoint(x1, y1); sc.addPathPoint(x2, y2)
        }
        CGPDFOperatorTableSetCallback(ops, "v", add4)
        CGPDFOperatorTableSetCallback(ops, "y", add4)

        // re — include all 4 corners so rotated/skewed rectangular clips have
        // an accurate bounding box in default user space.
        CGPDFOperatorTableSetCallback(ops, "re") { scanner, info in
            guard let (x, y, w, h) = PDFImageRectScanner.pop4(scanner) else { return }
            let sc = Unmanaged<ScannerState>.fromOpaque(info!).takeUnretainedValue().scanner
            sc.addPathPoint(x, y)
            sc.addPathPoint(x + w, y)
            sc.addPathPoint(x + w, y + h)
            sc.addPathPoint(x, y + h)
        }

        // Clip markers — apply on the next path-painting operator.
        let markClip: CGPDFOperatorCallback = { _, info in
            Unmanaged<ScannerState>.fromOpaque(info!).takeUnretainedValue().scanner
                .pendingClip = true
        }
        CGPDFOperatorTableSetCallback(ops, "W", markClip)
        CGPDFOperatorTableSetCallback(ops, "W*", markClip)

        // Path-painting operators end the current path (and commit a pending clip).
        let finishPath: CGPDFOperatorCallback = { _, info in
            Unmanaged<ScannerState>.fromOpaque(info!).takeUnretainedValue().scanner.endPath()
        }
        for op in ["n", "f", "F", "f*", "S", "s", "B", "B*", "b", "b*"] {
            CGPDFOperatorTableSetCallback(ops, op, finishPath)
        }

        // Do — paint XObject by name (resolves across Form → parent → Page Resources).
        CGPDFOperatorTableSetCallback(ops, "Do") { scanner, info in
            var nameCStr: UnsafePointer<Int8>? = nil
            guard CGPDFScannerPopName(scanner, &nameCStr), let cstr = nameCStr else { return }
            let st = Unmanaged<ScannerState>.fromOpaque(info!).takeUnretainedValue()
            guard let obj = CGPDFContentStreamGetResource(st.stream, "XObject", cstr) else { return }
            var xoStream: CGPDFStreamRef? = nil
            guard CGPDFObjectGetValue(obj, .stream, &xoStream),
                  let stream = xoStream,
                  let dict = CGPDFStreamGetDictionary(stream) else { return }

            var subtypeName: UnsafePointer<Int8>? = nil
            guard CGPDFDictionaryGetName(dict, "Subtype", &subtypeName),
                  let scstr = subtypeName else { return }

            if strcmp(scstr, "Image") == 0 {
                st.scanner.recordImage(dictionary: dict, inline: false)
            } else if strcmp(scstr, "Form") == 0 {
                st.scanner.scanForm(
                    stream: stream,
                    dictionary: dict,
                    parentStream: st.stream,
                    parentResources: st.resources
                )
            }
        }

        // EI — inline image (`BI ... ID ... EI`). CGPDFScanner pushes the parsed
        // inline image as a CGPDFStreamRef on the stack before invoking EI.
        CGPDFOperatorTableSetCallback(ops, "EI") { scanner, info in
            var inlineStream: CGPDFStreamRef? = nil
            guard CGPDFScannerPopStream(scanner, &inlineStream),
                  let stream = inlineStream,
                  let dict = CGPDFStreamGetDictionary(stream) else { return }
            Unmanaged<ScannerState>.fromOpaque(info!).takeUnretainedValue().scanner
                .recordImage(dictionary: dict, inline: true)
        }
    }

    @inline(__always)
    private static func pop2(_ scanner: CGPDFScannerRef) -> (CGFloat, CGFloat)? {
        var b: CGPDFReal = 0, a: CGPDFReal = 0
        guard CGPDFScannerPopNumber(scanner, &b),
              CGPDFScannerPopNumber(scanner, &a) else { return nil }
        return (CGFloat(a), CGFloat(b))
    }

    @inline(__always)
    private static func pop4(_ scanner: CGPDFScannerRef) -> (CGFloat, CGFloat, CGFloat, CGFloat)? {
        var d: CGPDFReal = 0, c: CGPDFReal = 0, b: CGPDFReal = 0, a: CGPDFReal = 0
        guard CGPDFScannerPopNumber(scanner, &d),
              CGPDFScannerPopNumber(scanner, &c),
              CGPDFScannerPopNumber(scanner, &b),
              CGPDFScannerPopNumber(scanner, &a) else { return nil }
        return (CGFloat(a), CGFloat(b), CGFloat(c), CGFloat(d))
    }

    @inline(__always)
    private static func pop6(_ scanner: CGPDFScannerRef) -> (CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat)? {
        var f: CGPDFReal = 0, e: CGPDFReal = 0, d: CGPDFReal = 0
        var c: CGPDFReal = 0, b: CGPDFReal = 0, a: CGPDFReal = 0
        guard CGPDFScannerPopNumber(scanner, &f),
              CGPDFScannerPopNumber(scanner, &e),
              CGPDFScannerPopNumber(scanner, &d),
              CGPDFScannerPopNumber(scanner, &c),
              CGPDFScannerPopNumber(scanner, &b),
              CGPDFScannerPopNumber(scanner, &a) else { return nil }
        return (CGFloat(a), CGFloat(b), CGFloat(c), CGFloat(d), CGFloat(e), CGFloat(f))
    }

    static func filterRects(_ src: [CGRect], pageBounds: CGRect) -> [CGRect] {
        let pageArea = pageBounds.width * pageBounds.height
        guard pageArea > 0 else { return [] }
        var keep: [CGRect] = []
        keep.reserveCapacity(src.count)
        for r in src {
            let clipped = r.standardized.intersection(pageBounds)
            if clipped.isNull || clipped.isEmpty { continue }
            if clipped.width < 4 || clipped.height < 4 { continue }
            let ar = max(clipped.width, clipped.height) / max(1, min(clipped.width, clipped.height))
            if ar > 16 { continue }
            if clipped.width * clipped.height > 0.85 * pageArea { continue }
            keep.append(clipped)
        }
        return keep
    }

    /// Decomposes the union of `rects` into a non-overlapping, vertically
    /// coalesced rectangle cover via a Y-band sweep with 1D interval merging.
    /// Guarantees no region is double-counted by the even-odd clip mask and
    /// merges stacked/tiled image strips to eliminate shared-edge seams.
    static func disjointCover(_ rects: [CGRect]) -> [CGRect] {
        if rects.isEmpty { return [] }
        @inline(__always) func q(_ v: CGFloat) -> CGFloat { (v * 10).rounded() / 10 }
        var qRects: [CGRect] = []
        qRects.reserveCapacity(rects.count)
        for r in rects {
            let x0 = q(r.minX), x1 = q(r.maxX)
            let y0 = q(r.minY), y1 = q(r.maxY)
            if x1 > x0, y1 > y0 {
                qRects.append(CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0))
            }
        }
        if qRects.count <= 1 { return qRects }

        var yCoords: [CGFloat] = []
        yCoords.reserveCapacity(qRects.count * 2)
        for r in qRects {
            yCoords.append(r.minY)
            yCoords.append(r.maxY)
        }
        yCoords.sort()
        var ya: [CGFloat] = []
        ya.reserveCapacity(yCoords.count)
        for y in yCoords where ya.last != y { ya.append(y) }
        guard ya.count > 1 else { return [] }

        var out: [CGRect] = []
        var prevBand: [(x0: CGFloat, x1: CGFloat, outIndex: Int)] = []
        var curBand: [(x0: CGFloat, x1: CGFloat, outIndex: Int)] = []
        var intervals: [(CGFloat, CGFloat)] = []
        intervals.reserveCapacity(qRects.count)

        for j in 0..<(ya.count - 1) {
            let y0 = ya[j], y1 = ya[j + 1]
            let yc = (y0 + y1) * 0.5
            intervals.removeAll(keepingCapacity: true)
            for r in qRects where r.minY <= yc && yc <= r.maxY {
                intervals.append((r.minX, r.maxX))
            }
            curBand.removeAll(keepingCapacity: true)
            guard !intervals.isEmpty else {
                prevBand.removeAll(keepingCapacity: true)
                continue
            }
            intervals.sort { $0.0 < $1.0 }

            var runStart = intervals[0].0
            var runEnd = intervals[0].1
            var prevCursor = 0

            func emitRun(_ x0: CGFloat, _ x1: CGFloat) {
                while prevCursor < prevBand.count && prevBand[prevCursor].x0 < x0 {
                    prevCursor += 1
                }
                if prevCursor < prevBand.count,
                   prevBand[prevCursor].x0 == x0,
                   prevBand[prevCursor].x1 == x1 {
                    let idx = prevBand[prevCursor].outIndex
                    out[idx].size.height = y1 - out[idx].origin.y
                    curBand.append((x0, x1, idx))
                    prevCursor += 1
                } else {
                    let idx = out.count
                    out.append(CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0))
                    curBand.append((x0, x1, idx))
                }
            }

            for k in 1..<intervals.count {
                let (ix0, ix1) = intervals[k]
                if ix0 <= runEnd {
                    if ix1 > runEnd { runEnd = ix1 }
                } else {
                    emitRun(runStart, runEnd)
                    runStart = ix0
                    runEnd = ix1
                }
            }
            emitRun(runStart, runEnd)
            swap(&prevBand, &curBand)
        }
        return out
    }
}

private final class ScannerState {
    unowned let scanner: PDFImageRectScanner
    let stream: CGPDFContentStreamRef
    let resources: CGPDFDictionaryRef?
    init(scanner: PDFImageRectScanner, stream: CGPDFContentStreamRef, resources: CGPDFDictionaryRef?) {
        self.scanner = scanner
        self.stream = stream
        self.resources = resources
    }
}
