import AppKit
import Foundation
import PDFKit
import Quartz

private var passed = 0
private var failed = 0

private func check(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
    if condition() {
        passed += 1
    } else {
        failed += 1
        fputs("FAIL [line \(line)]: \(message)\n", stderr)
    }
}

private func checkRect(_ actual: CGRect, _ expected: CGRect, tol: CGFloat = 0.25,
                       _ message: String, line: Int = #line) {
    let ok = abs(actual.minX - expected.minX) <= tol
        && abs(actual.minY - expected.minY) <= tol
        && abs(actual.width - expected.width) <= tol
        && abs(actual.height - expected.height) <= tol
    if ok {
        passed += 1
    } else {
        failed += 1
        fputs("FAIL [line \(line)]: \(message) — got \(actual), expected \(expected)\n", stderr)
    }
}

private func makeSolidImage(width: Int, height: Int, r: CGFloat, g: CGFloat, b: CGFloat) -> CGImage {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8,
        bytesPerRow: width * 4, space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.setFillColor(CGColor(srgbRed: r, green: g, blue: b, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return ctx.makeImage()!
}

/// Builds a minimal valid PDF 1.4 byte stream from numbered indirect objects
/// (1-based) so we can craft exact PDF content-stream edge cases (Form BBox,
/// repeated Form XObjects, inline images, inherited /Resources, unbalanced q).
private func buildRawPDF(objects: [String], rootObj: Int = 1) -> Data {
    var out = Data("%PDF-1.4\n".utf8)
    var offsets: [Int] = [0]
    for (idx, body) in objects.enumerated() {
        offsets.append(out.count)
        out.append(Data("\(idx + 1) 0 obj\n\(body)\nendobj\n".utf8))
    }
    let xrefPos = out.count
    out.append(Data("xref\n0 \(objects.count + 1)\n".utf8))
    out.append(Data("0000000000 65535 f \n".utf8))
    for i in 1...objects.count {
        out.append(Data(String(format: "%010d 00000 n \n", offsets[i]).utf8))
    }
    out.append(Data("trailer << /Size \(objects.count + 1) /Root \(rootObj) 0 R >>\nstartxref\n\(xrefPos)\n%%EOF\n".utf8))
    return out
}

// MARK: - 1. Dark Mode Rotation, CropBox, Transparent Background & Per-Document Isolation

private func testDarkModeRotationsCropAndIsolation() {
    let img = makeSolidImage(width: 64, height: 64, r: 1, g: 0, b: 0)
    let pdfData = NSMutableData()
    var mb = CGRect(x: 0, y: 0, width: 400, height: 600)
    var cb = CGRect(x: 40, y: 60, width: 300, height: 450)
    let consumer = CGDataConsumer(data: pdfData as CFMutableData)!
    let pdfCtx = CGContext(consumer: consumer, mediaBox: &mb, nil)!
    let info: [CFString: Any] = [
        kCGPDFContextCropBox: NSData(bytes: &cb, length: MemoryLayout<CGRect>.size)
    ]

    for _ in 0..<4 {
        pdfCtx.beginPDFPage(info as CFDictionary)
        // Intentionally unpainted (transparent) paper!
        pdfCtx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
        pdfCtx.fill(CGRect(x: 60, y: 80, width: 50, height: 30))
        pdfCtx.draw(img, in: CGRect(x: 150, y: 200, width: 100, height: 80))
        pdfCtx.endPDFPage()
    }
    pdfCtx.closePDF()

    let base = PDFDocument(data: pdfData as Data)!
    for (i, rot) in [0, 90, 180, 270].enumerated() {
        base.page(at: i)!.rotation = rot
    }
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("xeil_test_rot.pdf")
    let tmpExport = FileManager.default.temporaryDirectory.appendingPathComponent("xeil_test_export.pdf")
    defer {
        try? FileManager.default.removeItem(at: tmp)
        try? FileManager.default.removeItem(at: tmpExport)
    }
    check(base.write(to: tmp), "write synthetic rotated/cropped PDF")

    let delDark = XeilPDFDocumentDelegate()
    let docDark = PDFDocument(url: tmp)!
    docDark.delegate = delDark
    XeilPDFPage.setDarkMode(true, for: docDark)

    let delLight = XeilPDFDocumentDelegate()
    let docLight = PDFDocument(url: tmp)!
    docLight.delegate = delLight
    XeilPDFPage.setDarkMode(false, for: docLight)

    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    for i in 0..<4 {
        let page = docDark.page(at: i)!
        let box: PDFDisplayBox = .cropBox
        let displayRect = page.bounds(for: box).applying(page.transform(for: box)).standardized
        let w = Int(displayRect.width), h = Int(displayRect.height)
        let bm = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8,
            bytesPerRow: w * 4, space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        bm.clear(CGRect(x: 0, y: 0, width: w, height: h))
        page.draw(with: box, to: bm)

        let ptr = bm.data!.assumingMemoryBound(to: UInt8.self)
        var blackPx = 0, whitePx = 0, redPx = 0, otherPx = 0
        for k in stride(from: 0, to: w * h * 4, by: 4) {
            let r = ptr[k], g = ptr[k + 1], b = ptr[k + 2], a = ptr[k + 3]
            if a == 255 && r == 0 && g == 0 && b == 0 { blackPx += 1 }
            else if a == 255 && r == 255 && g == 255 && b == 255 { whitePx += 1 }
            else if a == 255 && r == 255 && g == 0 && b == 0 { redPx += 1 }
            else { otherPx += 1 }
        }
        check(blackPx == 125_500, "rot \(page.rotation) black paper px (\(blackPx))")
        check(whitePx == 1_500, "rot \(page.rotation) white inverted rect px (\(whitePx))")
        check(redPx == 8_000, "rot \(page.rotation) preserved red image px (\(redPx))")
        check(otherPx == 0, "rot \(page.rotation) unexpected px (\(otherPx))")
    }

    // Verify per-document isolation: docLight stays light while docDark is dark.
    let lightPage = docLight.page(at: 0)!
    let bmLight = CGContext(
        data: nil, width: 300, height: 450, bitsPerComponent: 8,
        bytesPerRow: 300 * 4, space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    bmLight.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    bmLight.fill(CGRect(x: 0, y: 0, width: 300, height: 450))
    lightPage.draw(with: .cropBox, to: bmLight)
    let lp = bmLight.data!.assumingMemoryBound(to: UInt8.self)
    let sampleIdx = (50 * 300 + 250) * 4
    check(lp[sampleIdx] == 255 && lp[sampleIdx + 1] == 255 && lp[sampleIdx + 2] == 255,
          "light window remains white while dark window is dark")

    // Verify export while darkMode == true does NOT burn inverted pages into file.
    XeilPDFPage.darkMode = true
    XeilPDFPage.setDarkMode(false, for: docDark)
    check(docDark.write(to: tmpExport), "export document")
    XeilPDFPage.setDarkMode(true, for: docDark)

    let reloaded = PDFDocument(url: tmpExport)!
    let bmExp = CGContext(
        data: nil, width: 300, height: 450, bitsPerComponent: 8,
        bytesPerRow: 300 * 4, space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    bmExp.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    bmExp.fill(CGRect(x: 0, y: 0, width: 300, height: 450))
    reloaded.page(at: 0)!.draw(with: .cropBox, to: bmExp)
    let ep = bmExp.data!.assumingMemoryBound(to: UInt8.self)
    check(ep[sampleIdx] == 255 && ep[sampleIdx + 1] == 255 && ep[sampleIdx + 2] == 255,
          "exported PDF paper is un-inverted white")
}

// MARK: - 2. PDFImageRectScanner Edge Cases

private func testScannerEdgeCases() {
    let gray40x40 = String(repeating: "A", count: 1600)

    // 2a. Form XObject /BBox clipping + repeated Form XObject + unbalanced `q` inside Form
    //     + page inheriting /Resources from parent /Pages node!
    let formStream = """
    q
    q
    200 0 0 200 0 0 cm
    /Im1 Do
    Q
    """ // deliberately missing one Q (unbalanced)
    let pageStream = """
    q
    1 0 0 1 20 30 cm
    /F1 Do
    Q
    q
    1 0 0 1 220 230 cm
    /F1 Do
    Q
    """
    let pdf1 = buildRawPDF(objects: [
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 /Resources << /XObject << /F1 5 0 R /Im1 6 0 R >> >> >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 500 500] /Contents 4 0 R >>",
        "<< /Length \(pageStream.utf8.count) >>\nstream\n\(pageStream)\nendstream",
        "<< /Type /XObject /Subtype /Form /BBox [0 0 100 80] /Length \(formStream.utf8.count) >>\nstream\n\(formStream)\nendstream",
        "<< /Type /XObject /Subtype /Image /Width 40 /Height 40 /ColorSpace /DeviceGray /BitsPerComponent 8 /Length 1600 >>\nstream\n\(gray40x40)\nendstream",
    ])
    let doc1 = PDFDocument(data: pdf1)!
    let rects1 = PDFImageRectScanner(page: doc1.page(at: 0)!.pageRef!).scan()
    check(rects1.count == 2, "repeated Form XObject detected twice (got \(rects1.count))")
    if rects1.count == 2 {
        let sorted = rects1.sorted { $0.minX < $1.minX }
        checkRect(sorted[0], CGRect(x: 20, y: 30, width: 100, height: 80), "Form 1 trimmed to /BBox")
        checkRect(sorted[1], CGRect(x: 220, y: 230, width: 100, height: 80), "Form 2 trimmed to /BBox after unbalanced q")
    }

    // 2b. Rotated `re W n` clip (45 deg) + stray empty-path `W n` + inline image `BI ... ID ... EI`
    let rot45: Double = 0.70710678
    let inlinePixels = String(repeating: "A", count: 32 * 32)
    let page2Stream = """
    W n
    q
    \(rot45) \(rot45) \(-rot45) \(rot45) 200 100 cm
    0 0 100 100 re W n
    100 0 0 100 0 0 cm
    /Im1 Do
    Q
    q
    60 0 0 50 10 350 cm
    BI
    /W 32 /H 32 /CS /G /BPC 8
    ID
    \(inlinePixels)
    EI
    Q
    """
    let pdf2 = buildRawPDF(objects: [
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 500 500] /Resources << /XObject << /Im1 5 0 R >> >> /Contents 4 0 R >>",
        "<< /Length \(page2Stream.utf8.count) >>\nstream\n\(page2Stream)\nendstream",
        "<< /Type /XObject /Subtype /Image /Width 40 /Height 40 /ColorSpace /DeviceGray /BitsPerComponent 8 /Length 1600 >>\nstream\n\(gray40x40)\nendstream",
    ])
    let doc2 = PDFDocument(data: pdf2)!
    let rects2 = PDFImageRectScanner(page: doc2.page(at: 0)!.pageRef!).scan()
    check(rects2.count == 2, "rotated clip + inline EI image both detected (got \(rects2.count): \(rects2))")
    if rects2.count == 2 {
        let sorted = rects2.sorted { $0.minY < $1.minY }
        checkRect(sorted[0], CGRect(x: 129.3, y: 100.0, width: 141.4, height: 141.4), tol: 0.5,
                  "45-deg rotated re W n keeps full 4-corner bbox")
        checkRect(sorted[1], CGRect(x: 10, y: 350, width: 60, height: 50), tol: 0.5,
                  "inline EI image rect detected")
    }
}

// MARK: - 3. disjointCover Coalescing, Exactness & Performance

private func testDisjointCover() {
    var strips: [CGRect] = []
    for i in 0..<100 {
        strips.append(CGRect(x: 50, y: CGFloat(i) * 4, width: 200, height: 4))
    }
    let coalesced = PDFImageRectScanner.disjointCover(strips)
    check(coalesced.count == 1, "100 stacked strips coalesce to 1 rect (got \(coalesced.count))")
    if let first = coalesced.first {
        checkRect(first, CGRect(x: 50, y: 0, width: 200, height: 400), "coalesced strip rect")
    }

    let a = CGRect(x: 0, y: 0, width: 100, height: 100)
    let b = CGRect(x: 50, y: 50, width: 100, height: 100)
    let cover = PDFImageRectScanner.disjointCover([a, b])
    var totalArea: CGFloat = 0
    for i in 0..<cover.count {
        totalArea += cover[i].width * cover[i].height
        for j in (i + 1)..<cover.count {
            let inter = cover[i].intersection(cover[j])
            check(inter.isNull || inter.isEmpty, "disjointCover output rects must not overlap")
        }
    }
    check(abs(totalArea - 17_500) < 0.1, "L-shape union area == 17500 (got \(totalArea))")

    var stress: [CGRect] = []
    for i in 0..<150 {
        stress.append(CGRect(x: CGFloat(i * 3), y: CGFloat(i * 2), width: 60, height: 40))
    }
    let t0 = CFAbsoluteTimeGetCurrent()
    let stressCover = PDFImageRectScanner.disjointCover(stress)
    let dtMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
    print("  [bench] disjointCover(150 staggered rects): \(String(format: "%.2f", dtMs)) ms (\(stressCover.count) rects)")
    check(!stressCover.isEmpty && dtMs < 50, "disjointCover(150 staggered) fast: \(String(format: "%.2f", dtMs)) ms")
}

// MARK: - 4. Dark Mode Markup Quads & Dark Mode Eraser Hit-Testing

private func testMarkupQuadsAndDarkEraser() {
    let qStd = XeilPDFPage.normalizedQuad(
        CGPoint(x: 10, y: 30), CGPoint(x: 110, y: 30),
        CGPoint(x: 10, y: 10), CGPoint(x: 110, y: 10)
    )
    check(qStd.upperLeft == CGPoint(x: 10, y: 30) && qStd.lowerRight == CGPoint(x: 110, y: 10),
          "standard quad unchanged")

    let qCyclic = XeilPDFPage.normalizedQuad(
        CGPoint(x: 10, y: 30), CGPoint(x: 110, y: 30),
        CGPoint(x: 110, y: 10), CGPoint(x: 10, y: 10)
    )
    check(qCyclic.lowerLeft == CGPoint(x: 10, y: 10) && qCyclic.lowerRight == CGPoint(x: 110, y: 10),
          "cyclic quad un-bowtied")

    let qFlipped = XeilPDFPage.normalizedQuad(
        CGPoint(x: 10, y: 10), CGPoint(x: 110, y: 10),
        CGPoint(x: 10, y: 30), CGPoint(x: 110, y: 30)
    )
    check(qFlipped.upperLeft == CGPoint(x: 10, y: 30) && qFlipped.lowerLeft == CGPoint(x: 10, y: 10),
          "bottom-first quad flipped right-side up")

    let page = PDFPage()
    let visibleAnn = PDFAnnotation(bounds: CGRect(x: 50, y: 100, width: 120, height: 16),
                                   forType: .highlight, withProperties: nil)
    let hiddenAnn = PDFAnnotation(bounds: CGRect(x: 50, y: 200, width: 120, height: 16),
                                  forType: .highlight, withProperties: nil)
    hiddenAnn.shouldDisplay = false
    page.addAnnotation(visibleAnn)
    page.addAnnotation(hiddenAnn)

    XeilPDFPage.configureAnnotationAppearance(visibleAnn, darkMode: true)
    XeilPDFPage.configureAnnotationAppearance(hiddenAnn, darkMode: true)

    check(visibleAnn.shouldDisplay == false, "dark mode hides native highlight pass")
    check(page.annotation(at: CGPoint(x: 100, y: 108)) == nil,
          "PDFKit page.annotation(at:) misses dark-mode highlight")
    check(PDFViewController.hitTestRemovableAnnotation(
        on: page, at: CGPoint(x: 100, y: 108), darkMode: true) === visibleAnn,
          "custom dark-mode eraser hit-test finds visible dark highlight")
    check(PDFViewController.hitTestRemovableAnnotation(
        on: page, at: CGPoint(x: 100, y: 208), darkMode: true) == nil,
          "custom dark-mode eraser hit-test ignores originally-hidden highlight")

    XeilPDFPage.configureAnnotationAppearance(visibleAnn, darkMode: false)
    XeilPDFPage.configureAnnotationAppearance(hiddenAnn, darkMode: false)
    check(visibleAnn.shouldDisplay == true && hiddenAnn.shouldDisplay == false,
          "light mode restores original shouldDisplay values")
}

// MARK: - 5. AnnotationStore Round-Trip, Bounds-Relative Quads, Dedup & Hashing

private func testAnnotationStoreAndHash() {
    let tmpDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("xeil_store_test_\(UUID().uuidString)", isDirectory: true)
    let pdfURL = tmpDir.appendingPathComponent("sample.pdf")
    try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let hashTestURL = tmpDir.appendingPathComponent("abc.txt")
    try? Data("abc".utf8).write(to: hashTestURL)
    let digest = XeilFileHash.sha256(at: hashTestURL)
    check(digest == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
          "XeilFileHash.sha256 matches SHA-256(\"abc\")")

    let pdfData = NSMutableData()
    var mb = CGRect(x: 0, y: 0, width: 400, height: 600)
    let consumer = CGDataConsumer(data: pdfData as CFMutableData)!
    let pdfCtx = CGContext(consumer: consumer, mediaBox: &mb, nil)!
    pdfCtx.beginPDFPage(nil)
    pdfCtx.endPDFPage()
    pdfCtx.closePDF()
    try? (pdfData as Data).write(to: pdfURL)

    let doc1 = PDFDocument(url: pdfURL)!
    let page1 = doc1.page(at: 0)!
    let hRect = CGRect(x: 80, y: 200, width: 150, height: 14)
    let hAnn = PDFAnnotation(bounds: hRect, forType: .highlight, withProperties: nil)
    hAnn.color = NSColor.systemYellow.withAlphaComponent(0.4)
    hAnn.contents = "important line"
    page1.addAnnotation(hAnn)

    let uAnn = PDFAnnotation(bounds: CGRect(x: 80, y: 170, width: 120, height: 12),
                             forType: .underline, withProperties: nil)
    uAnn.color = .systemBlue
    uAnn.contents = "underlined"
    page1.addAnnotation(uAnn)

    let sAnn = PDFAnnotation(bounds: CGRect(x: 80, y: 140, width: 100, height: 12),
                             forType: .strikeOut, withProperties: nil)
    sAnn.color = .systemRed
    sAnn.contents = "struck"
    page1.addAnnotation(sAnn)

    let nAnn = PDFAnnotation(bounds: CGRect(x: 40, y: 500, width: 20, height: 20),
                             forType: .text, withProperties: nil)
    nAnn.color = .systemOrange
    nAnn.contents = "my note"
    nAnn.iconType = .note
    page1.addAnnotation(nAnn)

    let storeDir = tmpDir.appendingPathComponent("store", isDirectory: true)
    let store1 = AnnotationStore(storeDirectory: storeDir)
    store1.snapshot(from: doc1)
    check(store1.all.count == 4, "snapshot captured all 4 annotation types (got \(store1.all.count))")
    store1.save(for: pdfURL)

    let doc2 = PDFDocument(url: pdfURL)!
    let store2 = AnnotationStore(storeDirectory: storeDir)
    store2.load(for: pdfURL)
    check(store2.all.count == 4, "reloaded all 4 annotations from disk")
    store2.apply(to: doc2)
    let reloadedAnns = doc2.page(at: 0)!.annotations.filter(XeilAnnotationKind.isRemovable)
    check(reloadedAnns.count == 4, "applied all 4 annotations to document (got \(reloadedAnns.count))")
    if let reloadedHighlight = reloadedAnns.first(where: { XeilAnnotationKind.normalizedType(of: $0) == "Highlight" }) {
        checkRect(reloadedHighlight.bounds, hRect, "highlight bounds preserved")
        let qpts = reloadedHighlight.quadrilateralPoints?.map(\.pointValue) ?? []
        check(qpts.count == 4, "highlight has 4 quad points")
        if qpts.count == 4 {
            check(qpts.allSatisfy { $0.x >= -0.1 && $0.x <= 150.1 && $0.y >= -0.1 && $0.y <= 14.1 },
                  "reloaded quadPoints are bounds-relative: \(qpts)")
        }
    }

    // Backwards-compatibility: legacy JSON without `type` or `quadPoints`
    let legacyJSON = """
    [{"page":1,"x":20,"y":30,"w":90,"h":12,"text":"legacy","color":"#ffeb3b"}]
    """
    let decodedLegacy = try? JSONDecoder().decode([AnnotationStore.Entry].self, from: Data(legacyJSON.utf8))
    check(decodedLegacy?.count == 1 && decodedLegacy?[0].type == nil, "decodes legacy highlight-only JSON")

    // Re-applying on top of already-present annotations must NOT duplicate them!
    store2.apply(to: doc2)
    let afterReapply = doc2.page(at: 0)!.annotations.filter(XeilAnnotationKind.isRemovable)
    check(afterReapply.count == 4, "re-applying store does not duplicate annotations (got \(afterReapply.count))")
}

// MARK: - 6. Fuzzy Search Correctness & Performance

private func testFuzzySearch() {
    let pdfData = NSMutableData()
    var mb = CGRect(x: 0, y: 0, width: 600, height: 800)
    let consumer = CGDataConsumer(data: pdfData as CFMutableData)!
    let pdfCtx = CGContext(consumer: consumer, mediaBox: &mb, nil)!
    let font = CTFontCreateWithName("Helvetica" as CFString, 10, nil)
    let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.black]

    let fillerLine = "The quick brown fox jumps over the lazy dog repeatedly across many lines of text."
    for p in 0..<30 {
        pdfCtx.beginPDFPage(nil)
        for lineIdx in 0..<45 {
            let text = (p == 15 && lineIdx == 10)
                ? "Quantum Entanglement Verify"
                : fillerLine
            let ctLine = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
            pdfCtx.textPosition = CGPoint(x: 30, y: 760 - CGFloat(lineIdx) * 15)
            CTLineDraw(ctLine, pdfCtx)
        }
        pdfCtx.endPDFPage()
    }
    pdfCtx.closePDF()

    let doc = PDFDocument(data: pdfData as Data)!
    let hits = PDFViewController.fuzzySearch(in: doc, query: "qev", caseInsensitive: true)
    check(hits.count == 1, "fuzzySearch finds subsequence across words (got \(hits.count))")
    let caseHits = PDFViewController.fuzzySearch(in: doc, query: "qev", caseInsensitive: false)
    check(caseHits.isEmpty, "case-sensitive fuzzySearch rejects case mismatch")

    let t0 = CFAbsoluteTimeGetCurrent()
    let miss = PDFViewController.fuzzySearch(in: doc, query: "zzzzz", caseInsensitive: true)
    let dtMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
    print("  [bench] fuzzySearch(non-matching, 30 dense pages): \(String(format: "%.2f", dtMs)) ms")
    check(miss.isEmpty && dtMs < 150,
          "non-matching fuzzySearch over 30 dense pages fast: \(String(format: "%.2f", dtMs)) ms")
}

// MARK: - 7. AI Guide Service Parsing & End-Matter Trimming

#if XEIL_AI_GUIDE
private func testAIGuideService() {
    let pages1 = [
        (1, "Introduction\nSee references in section 7."),
        (2, "Method\nWe prove theorem 1."),
        (3, "Results\n7. References\n[1] Smith 2020"),
    ]
    let cut1 = AIGuideService.endMatterCut(pages: pages1)
    check(cut1?.page == 3 && (cut1?.offset ?? -1) > 0, "endMatterCut finds '7. References' on page 3")

    let pages2 = [
        (1, "Intro"),
        (2, "Body"),
        (3, "12345 references\nSee references below.\nIV) Bibliography:\n[1] Doe"),
    ]
    let cut2 = AIGuideService.endMatterCut(pages: pages2)
    let p3NS = pages2[2].1 as NSString
    let bibOffset = p3NS.range(of: "IV) Bibliography:").location
    check(cut2?.page == 3 && cut2?.offset == bibOffset,
          "endMatterCut skips '12345 references' and body prose, cuts at 'IV) Bibliography:'")

    let raw = """
    Here is your guide:
    ```json
    {"title":"T {braces}","summary":"S \\"quoted\\" }","points":[{"page":1,"quote":"abc","heading":"H","importance":"key","explanation":"E"}]}
    ```
    """
    let decoded = AIGuideService.decodeGuide(from: raw)
    check(decoded?.title == "T {braces}" && decoded?.points.count == 1,
          "decodeGuide parses balanced JSON with escaped quotes and braces inside strings")
}
#endif

// MARK: - 8. About Panel Metadata

private func testAboutInfo() {
    let opts = XeilAboutInfo.options(from: [
        "CFBundleShortVersionString": "0.2.2",
        "XeilBuildDate": "2026-12-12 21:40 UTC",
        "XeilCommitSHA": "a1b2c3d",
    ])
    check((opts[.applicationVersion] as? String) == "0.2.2", "About applicationVersion matches plist")
    check((opts[.version] as? String) == "a1b2c3d", "About version carries commit SHA")
    let credits = (opts[.credits] as? NSAttributedString)?.string ?? ""
    check(credits.contains("Built: 2026-12-12 21:40 UTC"), "About credits include build date")
    check(credits.contains("Commit: a1b2c3d"), "About credits include commit SHA")

    let fallback = XeilAboutInfo.options(from: nil)
    let fallbackCredits = (fallback[.credits] as? NSAttributedString)?.string ?? ""
    check(fallbackCredits.contains("Built: unknown") && fallbackCredits.contains("Commit: unknown"),
          "About credits fall back cleanly outside bundle")
}

// MARK: - Entry Point

testDarkModeRotationsCropAndIsolation()
testScannerEdgeCases()
testDisjointCover()
testMarkupQuadsAndDarkEraser()
testAnnotationStoreAndHash()
testFuzzySearch()
#if XEIL_AI_GUIDE
testAIGuideService()
#endif
testAboutInfo()

if failed == 0 {
    print("XeilChecks: ALL \(passed) assertions passed.")
    exit(0)
} else {
    fputs("XeilChecks: \(failed) failed, \(passed) passed.\n", stderr)
    exit(1)
}
