import AppKit
import ObjectiveC
import PDFKit
import Quartz

private var originalAnnotationDisplayKey: UInt8 = 0

/// Custom PDFPage that delivers a crisp, vector-preserving dark mode that
/// keeps every raster image (photographs *and* figures) in its original
/// colors.
///
/// Approach (no per-pixel CPU work, no rasterization → text stays crisp
/// at any zoom level):
///
///   1. Let the superclass draw the page normally into the destination
///      context. This goes straight from the PDF's vector ops into the
///      target tile context — text gets full subpixel fidelity.
///   2. Find every raster Image XObject by scanning the page's content
///      stream with CGPDFScanner, tracking BOTH the CTM and the active
///      clipping path so each image's rect is its actually-visible region
///      (figures are frequently drawn from an oversized source image that is
///      clipped down to a small panel). Collapse those rects into a
///      non-overlapping cover of their union.
///   3. Clip to (page ∖ image-union) using the even-odd rule and apply a
///      *single* `.difference` white fill. `difference(x, 1) = 1 - x`, a
///      true color inversion on the GPU. Text and vector art invert; image
///      regions are masked out and keep their original colors.
///
/// Two rectangle hazards this avoids:
///   * White halos — without clip tracking an image's rect spilled past the
///     visible panel into the page margin, so that margin stayed white
///     ("un-inverted") on the dark page. Intersecting with the clip path
///     trims the rect to the visible panel.
///   * Checkerboards — inverting once under a single even-odd mask (vs.
///     invert-all + per-rect un-invert) keeps overlapping / duplicated image
///     rects from double-inverting into a black/white checkerboard. The cover
///     is non-overlapping for the same reason.
///
/// Image rects are cached per page (and persist across dark-mode toggles).
final class XeilPDFPage: PDFPage {

    /// Toggled by `PDFViewController`. Static because PDFKit instantiates
    /// page subclasses via Obj-C `+alloc`/`-init` which can skip Swift
    /// stored-property initialization — we *never* rely on Swift instance
    /// state staying valid across an `init`.
    static var darkMode: Bool = false

    private final class RectsBox: NSObject {
        let rects: [CGRect]
        init(_ r: [CGRect]) { self.rects = r }
    }

    private static let imageRectCache: NSCache<NSString, RectsBox> = {
        let c = NSCache<NSString, RectsBox>()
        c.countLimit = 256
        return c
    }()

    static func invalidateAll(in doc: PDFDocument?) {
        imageRectCache.removeAllObjects()
    }

    /// Suppress PDFKit's light-paper markup pass while dark mode is active.
    /// The original visibility is attached to each annotation so hidden source
    /// annotations stay hidden and light mode/export can restore the PDF state.
    static func configureAnnotationAppearance(in document: PDFDocument?, darkMode: Bool) {
        guard let document = document else { return }
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index) else { continue }
            for annotation in page.annotations {
                configureAnnotationAppearance(annotation, darkMode: darkMode)
            }
        }
    }

    static func configureAnnotationAppearance(_ annotation: PDFAnnotation, darkMode: Bool) {
        guard isMarkup(annotation) else { return }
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

    private func cacheKey(box: PDFDisplayBox) -> NSString {
        "\(ObjectIdentifier(self).hashValue):\(box.rawValue)" as NSString
    }

    override func draw(with box: PDFDisplayBox, to context: CGContext) {
        // Normal mode: just defer to PDFKit.
        if !XeilPDFPage.darkMode {
            super.draw(with: box, to: context)
            return
        }

        let bounds = self.bounds(for: box)

        // 1. Draw page normally (vector-crisp).
        super.draw(with: box, to: context)

        // 2. Invert exactly once everywhere EXCEPT raster image regions.
        //    Clipping with the even-odd rule (page rect + each image cover
        //    rect) carves the images out as holes: page background and text
        //    get a single `.difference` inversion, images are untouched and
        //    keep their original colors. A single masked invert (vs.
        //    invert-all + per-rect un-invert) is robust to overlapping image
        //    rects, which would otherwise double-invert into a checkerboard.
        //
        //    PDFKit renders the page in tiles, calling this once per tile with
        //    the tile as the context clip. We only need the image rects that
        //    fall in this tile: tiles with no image take a plain inverting
        //    fill (no clip path built), and image tiles add just their own
        //    holes rather than every rect on the page.
        let rects = imageRects(for: box, pageBounds: bounds)
        context.saveGState()
        context.setBlendMode(.difference)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        let tileRects = imageRectsIntersecting(context.boundingBoxOfClipPath, in: rects)
        if tileRects.isEmpty {
            context.fill(bounds)
        } else {
            context.beginPath()
            context.addRect(bounds)
            for r in tileRects { context.addRect(r) }
            context.clip(using: .evenOdd)
            context.fill(bounds)
        }
        context.restoreGState()
    }

    /// PDFKit's highlight renderer uses a multiply-style treatment designed
    /// for white paper. On an inverted black page it colors only the white
    /// glyphs and leaves no visible highlight band; its thin blue underline
    /// is similarly low-contrast. AnnotationMarkupOverlayView invokes this
    /// renderer with a page-to-overlay transform for live dark-aware markup.
    func drawDarkModeAnnotations(to context: CGContext) {
        for annotation in annotations {
            guard let original = Self.originalDisplayValue(for: annotation),
                  original.boolValue else {
                continue
            }
            let type = (annotation.type ?? "")
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            switch type {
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

    private static func isMarkup(_ annotation: PDFAnnotation) -> Bool {
        let type = (annotation.type ?? "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return type == "Highlight" || type == "Underline" || type == "StrikeOut"
    }

    private static func originalDisplayValue(for annotation: PDFAnnotation) -> NSNumber? {
        objc_getAssociatedObject(annotation, &originalAnnotationDisplayKey) as? NSNumber
    }

    private func drawDarkHighlight(_ annotation: PDFAnnotation, to context: CGContext) {
        let color = darkMarkupColor(annotation.color, minimumBrightness: 0.82)
            .withAlphaComponent(0.46)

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
        let verticalPadding = max(1.5, lineHeight * 0.65)
        let horizontalPadding: CGFloat = 0.75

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
        let color = darkMarkupColor(annotation.color, minimumBrightness: 0.92)
        let lineWidth = min(2, max(1, annotation.bounds.height * 0.09))

        context.saveGState()
        context.setBlendMode(.normal)
        context.setStrokeColor(color.cgColor)
        context.setLineCap(.round)
        context.setLineWidth(lineWidth)
        for quad in markupQuads(for: annotation) {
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

    private struct MarkupQuad {
        let upperLeft: CGPoint
        let upperRight: CGPoint
        let lowerLeft: CGPoint
        let lowerRight: CGPoint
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
                return MarkupQuad(
                    upperLeft: pagePoint(points[index]),
                    upperRight: pagePoint(points[index + 1]),
                    lowerLeft: pagePoint(points[index + 2]),
                    lowerRight: pagePoint(points[index + 3])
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

    private func darkMarkupColor(_ color: NSColor, minimumBrightness: CGFloat) -> NSColor {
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
        return NSColor(
            calibratedHue: hue,
            saturation: saturation,
            brightness: max(brightness, minimumBrightness),
            alpha: max(alpha, 0.9)
        )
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

    /// Returns a non-overlapping cover of every raster Image XObject painted
    /// by this page (trimmed to its visible/clipped region), in the same
    /// coordinate space as `bounds(for:)`.
    private func imageRects(for box: PDFDisplayBox, pageBounds: CGRect) -> [CGRect] {
        let key = cacheKey(box: box)
        if let cached = XeilPDFPage.imageRectCache.object(forKey: key) {
            return cached.rects
        }
        guard let cgPage = self.pageRef else { return [] }
        let scanner = PDFImageRectScanner(page: cgPage)
        let raw = scanner.scan()
        // CGPDFScanner walks in page default user space. PDFPage.bounds(for:)
        // returns the same box rect, so coordinates already match.
        XeilPDFPage.imageRectCache.setObject(RectsBox(raw), forKey: key)
        return raw
    }
}

// MARK: - CGPDFScanner-based image XObject rect extraction

/// Walks the page's content stream, tracks the CTM and the active clipping
/// path, and records the visible bounding rect (in default user space) of
/// every Image XObject painted via the `Do` operator. Recurses into Form
/// XObjects so figures wrapping an image still get detected.
final class PDFImageRectScanner {
    private let page: CGPDFPage
    private(set) var rects: [CGRect] = []
    private var ctmStack: [CGAffineTransform] = [.identity]
    /// Active clip bounding box (in default user space) per graphics-state
    /// level, kept in lock-step with `ctmStack` via `q`/`Q`. `.infinite`
    /// means "no clip".
    private var clipStack: [CGRect] = [.infinite]
    /// Bounding box (default user space) of the path currently being built.
    private var pathBBox: CGRect = .null
    /// Set by `W`/`W*`; the pending clip is applied on the next path-painting
    /// operator, intersecting the current clip with `pathBBox`.
    private var pendingClip = false
    private var visitedForms: Set<String> = []

    init(page: CGPDFPage) { self.page = page }

    func scan() -> [CGRect] {
        rects.removeAll(keepingCapacity: true)
        ctmStack = [.identity]
        clipStack = [.infinite]
        pathBBox = .null
        pendingClip = false
        guard let resources = page.dictionary?.get(name: "Resources") else { return rects }
        scanStream(page: page, resources: resources)
        return disjointCover(mergeRects(rects))
    }

    // MARK: path / clip helpers

    /// Adds a point (in the current user space) to the path bounding box,
    /// transformed into default user space by the current CTM.
    fileprivate func addPathPoint(_ x: CGFloat, _ y: CGFloat) {
        let p = CGPoint(x: x, y: y).applying(ctmStack.last ?? .identity)
        let r = CGRect(x: p.x, y: p.y, width: 0, height: 0)
        pathBBox = pathBBox.isNull ? r : pathBBox.union(r)
    }

    /// Ends the current path. If a clip was pending (`W`/`W*`), intersect the
    /// current clip with the path's bounding box.
    fileprivate func endPath() {
        if pendingClip {
            let i = clipStack.count - 1
            clipStack[i] = clipStack[i].intersection(pathBBox)
            pendingClip = false
        }
        pathBBox = .null
    }

    // MARK: streaming

    private func scanStream(page: CGPDFPage, resources: CGPDFDictionaryRef) {
        let ops = CGPDFOperatorTableCreate()!
        defer { CGPDFOperatorTableRelease(ops) }

        installOperators(ops, resources: resources, page: page)

        let state = ScannerState(scanner: self, resources: resources, page: page)
        let unmanaged = Unmanaged.passUnretained(state)

        let stream = CGPDFContentStreamCreateWithPage(page)
        let cgScanner = CGPDFScannerCreate(stream, ops, unmanaged.toOpaque())
        CGPDFScannerScan(cgScanner)
        CGPDFScannerRelease(cgScanner)
        CGPDFContentStreamRelease(stream)
    }

    private func scanForm(stream cgStream: CGPDFStreamRef, resources: CGPDFDictionaryRef, page: CGPDFPage) {
        let ops = CGPDFOperatorTableCreate()!
        defer { CGPDFOperatorTableRelease(ops) }

        installOperators(ops, resources: resources, page: page)

        let state = ScannerState(scanner: self, resources: resources, page: page)
        let unmanaged = Unmanaged.passUnretained(state)

        // CGPDFContentStreamCreateWithStream requires a non-nil parent stream.
        // Pass the page's stream as parent so resource lookups can fall back.
        let parent = CGPDFContentStreamCreateWithPage(page)
        let stream = CGPDFContentStreamCreateWithStream(cgStream, resources, parent)
        let cgScanner = CGPDFScannerCreate(stream, ops, unmanaged.toOpaque())
        CGPDFScannerScan(cgScanner)
        CGPDFScannerRelease(cgScanner)
        CGPDFContentStreamRelease(stream)
        CGPDFContentStreamRelease(parent)
    }

    private func installOperators(_ ops: CGPDFOperatorTableRef, resources: CGPDFDictionaryRef, page: CGPDFPage) {
        // q — save CTM + clip
        CGPDFOperatorTableSetCallback(ops, "q") { _, info in
            let st = Unmanaged<ScannerState>.fromOpaque(info!).takeUnretainedValue()
            st.scanner.ctmStack.append(st.scanner.ctmStack.last ?? .identity)
            st.scanner.clipStack.append(st.scanner.clipStack.last ?? .infinite)
        }
        // Q — restore CTM + clip
        CGPDFOperatorTableSetCallback(ops, "Q") { _, info in
            let st = Unmanaged<ScannerState>.fromOpaque(info!).takeUnretainedValue()
            if st.scanner.ctmStack.count > 1 { st.scanner.ctmStack.removeLast() }
            if st.scanner.clipStack.count > 1 { st.scanner.clipStack.removeLast() }
        }
        // cm — concat matrix: a b c d e f cm
        CGPDFOperatorTableSetCallback(ops, "cm") { scanner, info in
            let st = Unmanaged<ScannerState>.fromOpaque(info!).takeUnretainedValue()
            guard let nums = PDFImageRectScanner.popNumbers(scanner, 6) else { return }
            let m = CGAffineTransform(a: nums[0], b: nums[1], c: nums[2], d: nums[3], tx: nums[4], ty: nums[5])
            let top = st.scanner.ctmStack.removeLast()
            st.scanner.ctmStack.append(m.concatenating(top))
        }

        // Path construction — accumulate the path bounding box.
        CGPDFOperatorTableSetCallback(ops, "m") { scanner, info in
            let st = Unmanaged<ScannerState>.fromOpaque(info!).takeUnretainedValue()
            guard let n = PDFImageRectScanner.popNumbers(scanner, 2) else { return }
            st.scanner.addPathPoint(n[0], n[1])
        }
        CGPDFOperatorTableSetCallback(ops, "l") { scanner, info in
            let st = Unmanaged<ScannerState>.fromOpaque(info!).takeUnretainedValue()
            guard let n = PDFImageRectScanner.popNumbers(scanner, 2) else { return }
            st.scanner.addPathPoint(n[0], n[1])
        }
        CGPDFOperatorTableSetCallback(ops, "c") { scanner, info in
            let st = Unmanaged<ScannerState>.fromOpaque(info!).takeUnretainedValue()
            guard let n = PDFImageRectScanner.popNumbers(scanner, 6) else { return }
            st.scanner.addPathPoint(n[0], n[1]); st.scanner.addPathPoint(n[2], n[3]); st.scanner.addPathPoint(n[4], n[5])
        }
        CGPDFOperatorTableSetCallback(ops, "v") { scanner, info in
            let st = Unmanaged<ScannerState>.fromOpaque(info!).takeUnretainedValue()
            guard let n = PDFImageRectScanner.popNumbers(scanner, 4) else { return }
            st.scanner.addPathPoint(n[0], n[1]); st.scanner.addPathPoint(n[2], n[3])
        }
        CGPDFOperatorTableSetCallback(ops, "y") { scanner, info in
            let st = Unmanaged<ScannerState>.fromOpaque(info!).takeUnretainedValue()
            guard let n = PDFImageRectScanner.popNumbers(scanner, 4) else { return }
            st.scanner.addPathPoint(n[0], n[1]); st.scanner.addPathPoint(n[2], n[3])
        }
        CGPDFOperatorTableSetCallback(ops, "re") { scanner, info in
            let st = Unmanaged<ScannerState>.fromOpaque(info!).takeUnretainedValue()
            guard let n = PDFImageRectScanner.popNumbers(scanner, 4) else { return }
            st.scanner.addPathPoint(n[0], n[1]); st.scanner.addPathPoint(n[0] + n[2], n[1] + n[3])
        }

        // Clip markers — apply on the next path-painting operator.
        let markClip: CGPDFOperatorCallback = { _, info in
            let st = Unmanaged<ScannerState>.fromOpaque(info!).takeUnretainedValue()
            st.scanner.pendingClip = true
        }
        CGPDFOperatorTableSetCallback(ops, "W", markClip)
        CGPDFOperatorTableSetCallback(ops, "W*", markClip)

        // Path-painting operators end the current path (and commit a pending clip).
        let endPath: CGPDFOperatorCallback = { _, info in
            let st = Unmanaged<ScannerState>.fromOpaque(info!).takeUnretainedValue()
            st.scanner.endPath()
        }
        for op in ["n", "f", "F", "f*", "S", "s", "B", "B*", "b", "b*"] {
            CGPDFOperatorTableSetCallback(ops, op, endPath)
        }

        // Do — paint XObject by name.
        CGPDFOperatorTableSetCallback(ops, "Do") { scanner, info in
            let st = Unmanaged<ScannerState>.fromOpaque(info!).takeUnretainedValue()
            var nameCStr: UnsafePointer<Int8>? = nil
            guard CGPDFScannerPopName(scanner, &nameCStr), let cstr = nameCStr else { return }
            let name = String(cString: cstr)

            // Lookup XObjects dict in current resources.
            guard let xoDict = st.resources.get(name: "XObject") else { return }
            guard let xoStream = xoDict.getStream(name: name) else { return }

            let dict = CGPDFStreamGetDictionary(xoStream)!
            var subtypeName: UnsafePointer<Int8>? = nil
            guard CGPDFDictionaryGetName(dict, "Subtype", &subtypeName), let scstr = subtypeName else { return }
            let subtype = String(cString: scstr)

            let ctm = st.scanner.ctmStack.last ?? .identity
            // An Image XObject occupies the unit square [0,1]x[0,1] in its own space.
            // The current CTM maps that to user space.
            if subtype == "Image" {
                // Skip stencil masks — they're 1-bit alpha images used as
                // pattern templates, not photos. Their CTM is often
                // stretched into long thin strips.
                var isMask: CGPDFBoolean = 0
                CGPDFDictionaryGetBoolean(dict, "ImageMask", &isMask)
                if isMask != 0 { return }
                // Skip very-low-resolution images — usually decorative
                // pattern tiles, not content. Real photos / figures are at
                // least a few dozen pixels on a side.
                var w: CGPDFInteger = 0, h: CGPDFInteger = 0
                CGPDFDictionaryGetInteger(dict, "Width", &w)
                CGPDFDictionaryGetInteger(dict, "Height", &h)
                if w < 32 || h < 32 { return }
                let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
                var mapped = unit.applying(ctm)
                // Trim to the active clip — the image is only visible there.
                let clip = st.scanner.clipStack.last ?? .infinite
                if !clip.isInfinite {
                    mapped = mapped.intersection(clip)
                    if mapped.isNull || mapped.isEmpty { return }
                }
                st.scanner.rects.append(mapped)
                return
            }
            // Form XObject — recurse so wrapped images get caught.
            if subtype == "Form" {
                // Dedup by stream pointer to avoid infinite recursion.
                let token = "\(UInt(bitPattern: Int(bitPattern: xoStream)))"
                if st.scanner.visitedForms.contains(token) { return }
                st.scanner.visitedForms.insert(token)
                // Form may carry its own Matrix and Resources.
                var formMatrix = CGAffineTransform.identity
                var mArr: CGPDFArrayRef? = nil
                if CGPDFDictionaryGetArray(dict, "Matrix", &mArr), let arr = mArr,
                   CGPDFArrayGetCount(arr) == 6 {
                    var vals = [CGFloat](repeating: 0, count: 6)
                    for i in 0..<6 {
                        var v: CGPDFReal = 0
                        if CGPDFArrayGetNumber(arr, i, &v) { vals[i] = CGFloat(v) }
                    }
                    formMatrix = CGAffineTransform(a: vals[0], b: vals[1], c: vals[2], d: vals[3], tx: vals[4], ty: vals[5])
                }
                var formRes: CGPDFDictionaryRef? = nil
                CGPDFDictionaryGetDictionary(dict, "Resources", &formRes)
                let effectiveRes = formRes ?? st.resources

                // Push form CTM = formMatrix · parent CTM, and inherit the clip.
                let parentCTM = st.scanner.ctmStack.last ?? .identity
                st.scanner.ctmStack.append(formMatrix.concatenating(parentCTM))
                st.scanner.clipStack.append(st.scanner.clipStack.last ?? .infinite)
                st.scanner.scanForm(stream: xoStream, resources: effectiveRes, page: st.page)
                if st.scanner.ctmStack.count > 1 { st.scanner.ctmStack.removeLast() }
                if st.scanner.clipStack.count > 1 { st.scanner.clipStack.removeLast() }
            }
        }
        // BI / EI — inline image. The BT/EI bracket includes the image data.
        // We can't easily get the BI rect without parsing inline params, so
        // we skip; inline images are rare in modern PDFs.
    }

    /// Pops `count` numbers off the scanner stack into source order.
    fileprivate static func popNumbers(_ scanner: CGPDFScannerRef, _ count: Int) -> [CGFloat]? {
        var nums = [CGFloat](repeating: 0, count: count)
        for i in (0..<count).reversed() {
            var v: CGPDFReal = 0
            if !CGPDFScannerPopNumber(scanner, &v) { return nil }
            nums[i] = CGFloat(v)
        }
        return nums
    }

    private func mergeRects(_ src: [CGRect]) -> [CGRect] {
        let pageBounds = page.getBoxRect(.mediaBox)
        var keep: [CGRect] = []
        for r in src {
            // Clip to page bounds — drop anything that doesn't intersect.
            let clipped = r.standardized.intersection(pageBounds)
            if clipped.isNull || clipped.isEmpty { continue }
            // Drop tiny rects (likely glyph-mask images or vector accents).
            if clipped.width < 4 || clipped.height < 4 { continue }
            // Drop extreme-aspect-ratio rects — these are almost always a
            // CTM bug or a degenerate Form XObject (single-pixel patterns,
            // gradient stops, etc.) rather than a real photo/figure.
            let ar = max(clipped.width, clipped.height) / max(1, min(clipped.width, clipped.height))
            if ar > 16 { continue }
            // Drop rects covering nearly the whole page (a Form wrapping
            // every glyph as an image, which would disable dark mode).
            if clipped.width * clipped.height > 0.85 * pageBounds.width * pageBounds.height { continue }
            keep.append(clipped)
        }
        return keep
    }

    /// Decomposes the union of `rects` into a set of *non-overlapping*
    /// rectangles via coordinate compression. The result covers exactly the
    /// same area as the union but with no overlaps, so it can be used as
    /// even-odd clip holes without any region being counted twice (which is
    /// what produced the overlapping-image checkerboard).
    private func disjointCover(_ rects: [CGRect]) -> [CGRect] {
        if rects.isEmpty { return [] }
        // Quantize edges to 0.1pt to collapse near-duplicate float edges
        // into shared grid lines (avoids sub-pixel sliver bands).
        func q(_ v: CGFloat) -> CGFloat { (v * 10).rounded() / 10 }
        var xset = Set<CGFloat>(), yset = Set<CGFloat>()
        for r in rects {
            xset.insert(q(r.minX)); xset.insert(q(r.maxX))
            yset.insert(q(r.minY)); yset.insert(q(r.maxY))
        }
        let xa = xset.sorted(), ya = yset.sorted()
        guard xa.count > 1, ya.count > 1 else { return [] }
        var out: [CGRect] = []
        // Sweep each horizontal band; emit maximal covered horizontal runs.
        for j in 0..<(ya.count - 1) {
            let y0 = ya[j], y1 = ya[j + 1]
            if y1 - y0 <= 0 { continue }
            let yc = (y0 + y1) / 2
            var runStart: CGFloat? = nil
            for i in 0..<(xa.count - 1) {
                let x0 = xa[i], x1 = xa[i + 1]
                let xc = (x0 + x1) / 2
                let covered = rects.contains { $0.contains(CGPoint(x: xc, y: yc)) }
                if covered {
                    if runStart == nil { runStart = x0 }
                } else if let s = runStart {
                    out.append(CGRect(x: s, y: y0, width: x0 - s, height: y1 - y0))
                    runStart = nil
                }
            }
            if let s = runStart {
                out.append(CGRect(x: s, y: y0, width: (xa.last ?? s) - s, height: y1 - y0))
            }
        }
        return out
    }
}

private final class ScannerState {
    unowned let scanner: PDFImageRectScanner
    let resources: CGPDFDictionaryRef
    let page: CGPDFPage
    init(scanner: PDFImageRectScanner, resources: CGPDFDictionaryRef, page: CGPDFPage) {
        self.scanner = scanner
        self.resources = resources
        self.page = page
    }
}

// MARK: - CGPDFDictionary helpers

private extension CGPDFDictionaryRef {
    func get(name: String) -> CGPDFDictionaryRef? {
        var out: CGPDFDictionaryRef? = nil
        return CGPDFDictionaryGetDictionary(self, name, &out) ? out : nil
    }
    func getStream(name: String) -> CGPDFStreamRef? {
        var out: CGPDFStreamRef? = nil
        return CGPDFDictionaryGetStream(self, name, &out) ? out : nil
    }
}
