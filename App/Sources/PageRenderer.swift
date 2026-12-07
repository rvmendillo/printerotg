import UIKit
import WordCore

/// Lays the document out on pages using its page setup and renders each page,
/// either to PDF (AirPrint, IPP, sharing) or to 1-bit bitmaps for raw drivers.
/// This is the PrinterShare approach: the phone rasterizes, the printer only
/// receives dots, so no printer-side font or driver support is needed.
///
/// Prints the document as if all tracked changes were accepted, with header,
/// footer, page numbers, watermark, page borders, columns, line numbers and
/// footnotes (collected at the end of the page they are referenced on).
enum PageRenderer {
    static func pageSize(_ p: PageSetup) -> CGSize {
        let w = CGFloat(p.widthTwips) / 20, h = CGFloat(p.heightTwips) / 20
        return p.landscape ? CGSize(width: max(w, h), height: min(w, h)) : CGSize(width: min(w, h), height: max(w, h))
    }

    /// Makes a form feed (page break) start the next page.
    private final class BreakDelegate: NSObject, NSLayoutManagerDelegate {
        func layoutManager(_ lm: NSLayoutManager, shouldUse action: NSLayoutManager.ControlCharacterAction,
                           forControlCharacterAt index: Int) -> NSLayoutManager.ControlCharacterAction {
            guard let s = lm.textStorage, index < s.length else { return action }
            return (s.string as NSString).character(at: index) == 0x0C ? .containerBreak : action
        }
    }

    struct Layout {
        let lm: NSLayoutManager
        let storage: NSTextStorage
        let delegate: NSObject
        let containers: [NSTextContainer]
        let origins: [CGPoint]
        let columns: Int
        let size: CGSize
        let doc: WordDocument
        var pageCount: Int { (containers.count + columns - 1) / columns }
    }

    static func layout(_ original: WordDocument) -> Layout {
        var doc = original
        doc.acceptAllRevisions()
        let p = doc.page
        let size = pageSize(p)
        let top = CGFloat(p.marginTop) / 20, bottom = CGFloat(p.marginBottom) / 20
        let left = CGFloat(p.marginLeft) / 20, right = CGFloat(p.marginRight) / 20
        let text = NSMutableAttributedString(attributedString: AttributedConverter.attributed(from: doc))
        let all = NSRange(location: 0, length: text.length)
        // Print in black on white regardless of dark mode.
        text.enumerateAttribute(.foregroundColor, in: all) { v, r, _ in
            if (v as? UIColor) == UIColor.label || v == nil { text.addAttribute(.foregroundColor, value: UIColor.black, range: r) }
        }
        text.removeAttribute(.link, range: all)
        let storage = NSTextStorage(attributedString: text)
        let lm = NSLayoutManager()
        let delegate = BreakDelegate()
        lm.delegate = delegate
        storage.addLayoutManager(lm)
        let columns = max(1, min(p.columns, 4))
        let gap: CGFloat = 36
        // Room at the bottom of each page for footnotes.
        let noteReserve = doc.footnotes.isEmpty ? 0 : min((size.height - top - bottom) * 0.3, CGFloat(doc.footnotes.count) * 13 + 12)
        let bodyHeight = max(72, size.height - top - bottom - noteReserve)
        let colWidth = max(72, (size.width - left - right - gap * CGFloat(columns - 1)) / CGFloat(columns))
        var containers: [NSTextContainer] = []
        var origins: [CGPoint] = []
        // Add containers until all glyphs are placed.
        repeat {
            let i = containers.count % columns
            let c = NSTextContainer(size: CGSize(width: colWidth, height: bodyHeight))
            c.lineFragmentPadding = 0
            lm.addTextContainer(c)
            containers.append(c)
            origins.append(CGPoint(x: left + CGFloat(i) * (colWidth + gap), y: top))
            _ = lm.glyphRange(for: c)
        } while lm.numberOfGlyphs > 0
            && lm.textContainer(forGlyphAt: lm.numberOfGlyphs - 1, effectiveRange: nil) == nil
            && containers.count < 4000
        return Layout(lm: lm, storage: storage, delegate: delegate, containers: containers, origins: origins,
                      columns: columns, size: size, doc: doc)
    }

    /// Draws page `index` (0-based) into the current context.
    static func draw(_ l: Layout, page index: Int, lineCounter: inout Int, gray: Bool = false) {
        let doc = l.doc, p = doc.page, size = l.size
        let left = CGFloat(p.marginLeft) / 20, right = CGFloat(p.marginRight) / 20
        let top = CGFloat(p.marginTop) / 20, bottom = CGFloat(p.marginBottom) / 20
        let small = UIFont.systemFont(ofSize: 9)

        if let wm = doc.watermark, !wm.isEmpty, let ctx = UIGraphicsGetCurrentContext() {
            ctx.saveGState()
            ctx.translateBy(x: size.width / 2, y: size.height / 2)
            ctx.rotate(by: -.pi / 4)
            let diag = hypot(size.width, size.height) * 0.7
            var fontSize: CGFloat = 120
            var attrs: [NSAttributedString.Key: Any] = [:]
            repeat {
                attrs = [.font: UIFont.boldSystemFont(ofSize: fontSize), .foregroundColor: UIColor(white: 0.85, alpha: 1)]
                fontSize -= 6
            } while (wm as NSString).size(withAttributes: attrs).width > diag && fontSize > 12
            let ts = (wm as NSString).size(withAttributes: attrs)
            (wm as NSString).draw(at: CGPoint(x: -ts.width / 2, y: -ts.height / 2), withAttributes: attrs)
            ctx.restoreGState()
        }
        if p.pageBorders {
            UIColor.black.setStroke()
            let path = UIBezierPath(rect: CGRect(x: 24, y: 24, width: size.width - 48, height: size.height - 48))
            path.lineWidth = 1.5
            path.stroke()
        }
        let textAttrs: [NSAttributedString.Key: Any] = [.font: small, .foregroundColor: UIColor.black]
        if let h = doc.header, !h.isEmpty {
            let r = CGRect(x: left, y: max(18, top / 2 - 6), width: size.width - left - right, height: top / 2)
            (h as NSString).draw(in: r, withAttributes: textAttrs)
        }
        var footerLines: [String] = []
        if let f = doc.footer, !f.isEmpty { footerLines.append(f) }
        if doc.pageNumbers { footerLines.append("Page \(index + 1)") }
        if !footerLines.isEmpty {
            let ps = NSMutableParagraphStyle()
            ps.alignment = doc.pageNumbers && doc.footer == nil ? .center : .natural
            var a = textAttrs
            a[.paragraphStyle] = ps
            let text = footerLines.joined(separator: "\n") as NSString
            let r = CGRect(x: left, y: size.height - bottom / 2 - 6, width: size.width - left - right, height: bottom / 2)
            text.draw(in: r, withAttributes: a)
        }

        // Body columns.
        var lines = lineCounter
        defer { lineCounter = lines }
        var noteIds: [(Int, String)] = []
        for k in 0..<l.columns {
            let ci = index * l.columns + k
            guard ci < l.containers.count else { break }
            let c = l.containers[ci], o = l.origins[ci]
            let g = l.lm.glyphRange(for: c)
            l.lm.drawBackground(forGlyphRange: g, at: o)
            l.lm.drawGlyphs(forGlyphRange: g, at: o)
            let chars = l.lm.characterRange(forGlyphRange: g, actualGlyphRange: nil)
            l.storage.enumerateAttribute(AttributedConverter.noteKey, in: chars) { v, r, _ in
                if let v = v as? String, !v.hasSuffix(":e"), let id = Int(v) {
                    noteIds.append((id, (l.storage.string as NSString).substring(with: r)))
                }
            }
            if p.lineNumbers && k == 0 {
                l.lm.enumerateLineFragments(forGlyphRange: g) { rect, _, _, _, _ in
                    lines += 1
                    let s = "\(lines)" as NSString
                    let sz = s.size(withAttributes: textAttrs)
                    s.draw(at: CGPoint(x: o.x - sz.width - 10, y: o.y + rect.midY - sz.height / 2), withAttributes: textAttrs)
                }
            } else if p.lineNumbers {
                l.lm.enumerateLineFragments(forGlyphRange: g) { _, _, _, _, _ in lines += 1 }
            }
        }
        // Footnotes referenced on this page, above the bottom margin.
        if !noteIds.isEmpty {
            let lines = noteIds.map { id, mark in "\(mark) \(doc.footnotes.first { $0.id == id }?.text ?? "")" }
            let text = lines.joined(separator: "\n") as NSString
            let width = size.width - left - right
            let h = text.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude), options: .usesLineFragmentOrigin,
                                      attributes: textAttrs, context: nil).height
            let y = size.height - bottom - h + 6
            UIColor.black.setStroke()
            let line = UIBezierPath()
            line.move(to: CGPoint(x: left, y: y - 4)); line.addLine(to: CGPoint(x: left + 120, y: y - 4))
            line.lineWidth = 0.5
            line.stroke()
            text.draw(in: CGRect(x: left, y: y, width: width, height: h + 2), withAttributes: textAttrs)
        }
    }

    static func pdf(_ doc: WordDocument) -> Data {
        let l = layout(doc)
        let r = UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: l.size))
        var counter = 0
        return r.pdfData { ctx in
            for i in 0..<max(1, l.pageCount) {
                ctx.beginPage()
                draw(l, page: i, lineCounter: &counter)
            }
        }
    }

    /// Renders every page at `dpi` and dithers to 1 bit.
    static func bitmaps(_ doc: WordDocument, dpi: Int) -> [MonoBitmap] {
        let l = layout(doc)
        let scale = CGFloat(dpi) / 72
        let w = Int(l.size.width * scale), h = Int(l.size.height * scale)
        var counter = 0
        return (0..<max(1, l.pageCount)).map { i in
            var gray = [UInt8](repeating: 255, count: w * h)
            gray.withUnsafeMutableBytes { buf in
                guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                          bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
                ctx.translateBy(x: 0, y: CGFloat(h))
                ctx.scaleBy(x: scale, y: -scale)
                UIGraphicsPushContext(ctx)
                draw(l, page: i, lineCounter: &counter)
                UIGraphicsPopContext()
            }
            return MonoBitmap.dithered(gray: gray, width: w, height: h, dpi: dpi)
        }
    }
}
