import UIKit
import WordCore

/// Lays the document out on pages using its page setup and renders each page,
/// either to PDF (AirPrint, IPP, sharing) or to 1-bit bitmaps for raw drivers.
/// This is the PrinterShare approach: the phone rasterizes, the printer only
/// receives dots, so no printer-side font or driver support is needed.
enum PageRenderer {
    static func pageSize(_ p: PageSetup) -> CGSize {
        let w = CGFloat(p.widthTwips) / 20, h = CGFloat(p.heightTwips) / 20
        return p.landscape ? CGSize(width: max(w, h), height: min(w, h)) : CGSize(width: w, height: h)
    }

    /// Text-frame rects per page, in points.
    private static func layout(_ doc: WordDocument) -> (NSLayoutManager, NSTextStorage, [NSTextContainer], CGSize, CGFloat) {
        let size = pageSize(doc.page)
        let margin = CGFloat(doc.page.marginTwips) / 20
        let text = NSMutableAttributedString(attributedString: AttributedConverter.attributed(from: doc))
        // Print in black on white regardless of dark mode.
        text.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: text.length)) { v, r, _ in
            if (v as? UIColor) == UIColor.label || v == nil { text.addAttribute(.foregroundColor, value: UIColor.black, range: r) }
        }
        let storage = NSTextStorage(attributedString: text)
        let lm = NSLayoutManager()
        storage.addLayoutManager(lm)
        var containers: [NSTextContainer] = []
        let frame = CGSize(width: size.width - 2 * margin, height: size.height - 2 * margin)
        // Add containers until all glyphs are placed. Page breaks (\f) force a new page.
        repeat {
            let c = NSTextContainer(size: frame)
            c.lineFragmentPadding = 0
            lm.addTextContainer(c)
            containers.append(c)
            _ = lm.glyphRange(for: c)
        } while lm.numberOfGlyphs > 0
            && lm.textContainer(forGlyphAt: lm.numberOfGlyphs - 1, effectiveRange: nil) == nil
            && containers.count < 2000
        return (lm, storage, containers, size, margin)
    }

    static func pdf(_ doc: WordDocument) -> Data {
        let (lm, _, containers, size, margin) = layout(doc)
        let r = UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: size))
        return r.pdfData { ctx in
            for c in containers {
                ctx.beginPage()
                let g = lm.glyphRange(for: c)
                lm.drawBackground(forGlyphRange: g, at: CGPoint(x: margin, y: margin))
                lm.drawGlyphs(forGlyphRange: g, at: CGPoint(x: margin, y: margin))
            }
        }
    }

    /// Renders every page at `dpi` and dithers to 1 bit.
    static func bitmaps(_ doc: WordDocument, dpi: Int) -> [MonoBitmap] {
        let (lm, _, containers, size, margin) = layout(doc)
        let scale = CGFloat(dpi) / 72
        let w = Int(size.width * scale), h = Int(size.height * scale)
        return containers.map { c in
            var gray = [UInt8](repeating: 255, count: w * h)
            gray.withUnsafeMutableBytes { buf in
                guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                          bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
                ctx.translateBy(x: 0, y: CGFloat(h))
                ctx.scaleBy(x: scale, y: -scale)
                UIGraphicsPushContext(ctx)
                lm.drawGlyphs(forGlyphRange: lm.glyphRange(for: c), at: CGPoint(x: margin, y: margin))
                UIGraphicsPopContext()
            }
            return MonoBitmap.dithered(gray: gray, width: w, height: h, dpi: dpi)
        }
    }
}
