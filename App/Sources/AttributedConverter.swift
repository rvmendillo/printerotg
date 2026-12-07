import UIKit
import WordCore

/// A picture in the text view that remembers the original file data, so it
/// is saved back unchanged.
final class ImageAttachment: NSTextAttachment {
    var inline: InlineImage

    init(_ inline: InlineImage, maxWidth: CGFloat = 480) {
        self.inline = inline
        super.init(data: nil, ofType: nil)
        image = UIImage(data: inline.data)
        var w = CGFloat(inline.widthEMU) / 12700, h = CGFloat(inline.heightEMU) / 12700
        if w <= 0 || h <= 0, let img = image { w = img.size.width; h = img.size.height }
        if w > maxWidth { h = h * maxWidth / w; w = maxWidth }
        bounds = CGRect(x: 0, y: 0, width: max(w, 8), height: max(h, 8))
    }

    required init?(coder: NSCoder) { nil }
}

/// Converts between the WordCore model and NSAttributedString for UITextView.
/// Paragraph style id, list info, notes, comments, tracked changes, fields
/// and equations ride along as custom attributes so editing keeps them.
enum AttributedConverter {
    static let styleKey = NSAttributedString.Key("wc.styleId")
    static let listKey = NSAttributedString.Key("wc.list")       // "numId:level"
    static let indentKey = NSAttributedString.Key("wc.indent")   // Int, twips
    static let noteKey = NSAttributedString.Key("wc.note")       // "id" or "id:e"
    static let commentKey = NSAttributedString.Key("wc.comment") // Int
    static let revKey = NSAttributedString.Key("wc.rev")         // "i|author|date" / "d|author|date"
    static let fieldKey = NSAttributedString.Key("wc.field")     // "id|instruction"
    static let mathKey = NSAttributedString.Key("wc.math")       // original OMML, "" if none
    static let vertKey = NSAttributedString.Key("wc.vert")       // "superscript|22" (half-points or "-")
    static let pageBreak = "\u{0C}"

    /// Attributes that belong to the text they were made for; typing next to
    /// them must not continue them.
    static let objectKeys: [NSAttributedString.Key] = [noteKey, commentKey, revKey, fieldKey, mathKey, vertKey, .link, .attachment]

    static func attributed(from doc: WordDocument) -> NSAttributedString {
        let out = NSMutableAttributedString()
        for (i, block) in doc.blocks.enumerated() {
            switch block {
            case .paragraph(let p): out.append(paragraph(p, hyphenate: doc.hyphenation))
            case .pageBreak: out.append(NSAttributedString(string: pageBreak, attributes: [.font: font(for: Run(text: ""), style: nil)]))
            case .table(let t):
                // Tables edit as tab-separated rows; structure is rebuilt on save.
                let text = t.rows.map { $0.map { $0.paragraphs.map(\.text).joined(separator: " ") }.joined(separator: "\t") }
                    .joined(separator: "\n")
                out.append(NSAttributedString(string: text, attributes: [.font: font(for: Run(text: ""), style: nil),
                                                                         .foregroundColor: UIColor.label,
                                                                         styleKey: "wc.table"]))
            }
            if i < doc.blocks.count - 1 { out.append(NSAttributedString(string: "\n")) }
        }
        return out
    }

    static func paragraphStyle(_ p: Paragraph, hyphenate: Bool) -> NSMutableParagraphStyle {
        let ps = NSMutableParagraphStyle()
        switch p.alignment {
        case .center: ps.alignment = .center
        case .right: ps.alignment = .right
        case .both: ps.alignment = .justified
        default: ps.alignment = .natural
        }
        ps.paragraphSpacing = 8
        var indent = CGFloat(p.leftIndentTwips ?? 0) / 20
        if p.numberingId != nil { indent += 36 + CGFloat(p.listLevel) * 18 }
        ps.headIndent = indent
        ps.firstLineHeadIndent = p.numberingId != nil ? indent - 18 : indent
        if hyphenate { ps.hyphenationFactor = 1 }
        return ps
    }

    private static func paragraph(_ p: Paragraph, hyphenate: Bool) -> NSAttributedString {
        var base: [NSAttributedString.Key: Any] = [.paragraphStyle: paragraphStyle(p, hyphenate: hyphenate)]
        if let s = p.styleId { base[styleKey] = s }
        if let n = p.numberingId { base[listKey] = "\(n):\(p.listLevel)" }
        if let i = p.leftIndentTwips { base[indentKey] = i }
        let s = NSMutableAttributedString()
        if p.numberingId != nil {
            var a = base
            a[.font] = font(for: Run(text: ""), style: p.styleId)
            s.append(NSAttributedString(string: p.numberingId == 1 ? "•\t" : "–\t", attributes: a))
        }
        for r in p.runs { s.append(run(r, base: base, style: p.styleId)) }
        if p.runs.isEmpty {
            var a = base
            a[.font] = font(for: Run(text: ""), style: p.styleId)
            s.append(NSAttributedString(string: "", attributes: a))
        }
        return s
    }

    static func run(_ r: Run, base: [NSAttributedString.Key: Any], style: String?) -> NSAttributedString {
        var a = base
        var f = font(for: r, style: style)
        if let v = r.verticalAlign {
            a[vertKey] = "\(v)|\(r.halfPoints.map(String.init) ?? "-")"
            a[.baselineOffset] = v == "superscript" ? f.pointSize * 0.35 : -f.pointSize * 0.15
            f = f.withSize(f.pointSize * 0.65)
        }
        a[.font] = f
        if r.underline { a[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        if r.strike { a[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        if let h = r.highlight, let c = highlightColors[h] { a[.backgroundColor] = c }
        if let c = r.color, let ui = UIColor(hex: c) { a[.foregroundColor] = ui } else { a[.foregroundColor] = UIColor.label }
        if let l = r.link { a[.link] = l }
        if let n = r.note { a[noteKey] = n.endnote ? "\(n.id):e" : "\(n.id)" }
        if let c = r.commentId { a[commentKey] = c }
        if let rev = r.revision { a[revKey] = "\(rev.kind == .insert ? "i" : "d")|\(rev.author)|\(rev.date)" }
        if let fld = r.field { a[fieldKey] = "\(fld.id)|\(fld.instruction)" }
        if let m = r.mathXML { a[mathKey] = m }
        if let img = r.image {
            let s = NSMutableAttributedString(attachment: ImageAttachment(img))
            s.addAttributes(a, range: NSRange(location: 0, length: s.length))
            return s
        }
        return NSAttributedString(string: r.text, attributes: a)
    }

    static func font(for r: Run, style: String?) -> UIFont {
        var size = CGFloat(r.halfPoints ?? 22) / 2
        var bold = r.bold
        var italic = r.italic
        if r.halfPoints == nil {
            switch style {
            case "Title": size = 28
            case "Heading1": size = 16; bold = true
            case "Heading2": size = 13; bold = true
            case "Caption": size = 9; italic = true
            default: break
            }
        }
        var f = r.font.flatMap { UIFont(name: $0, size: size) } ?? UIFont.systemFont(ofSize: size)
        if r.font == "Cambria Math" || r.mathXML != nil { f = UIFont(name: "TimesNewRomanPSMT", size: size) ?? f }
        var traits: UIFontDescriptor.SymbolicTraits = []
        if bold { traits.insert(.traitBold) }
        if italic { traits.insert(.traitItalic) }
        if !traits.isEmpty, let d = f.fontDescriptor.withSymbolicTraits(traits) { f = UIFont(descriptor: d, size: size) }
        return f
    }

    static func document(from s: NSAttributedString, keeping old: WordDocument? = nil) -> WordDocument {
        var doc = old ?? WordDocument()
        doc.blocks = []
        let ns = s.string as NSString
        var location = 0
        while location <= ns.length {
            let lineRange = ns.lineRange(for: NSRange(location: location, length: 0))
            var content = lineRange
            if content.length > 0, ns.character(at: content.upperBound - 1) == 10 { content.length -= 1 }
            let lineText = ns.substring(with: content)
            if lineText == pageBreak {
                doc.blocks.append(.pageBreak)
            } else if content.length > 0, s.attribute(styleKey, at: content.location, effectiveRange: nil) as? String == "wc.table" {
                let cells = lineText.components(separatedBy: "\t").map { TableCell(paragraphs: [Paragraph(runs: [Run(text: $0)])]) }
                if case .table(var t)? = doc.blocks.last {
                    t.rows.append(cells); doc.blocks[doc.blocks.count - 1] = .table(t)
                } else {
                    doc.blocks.append(.table(Table(rows: [cells])))
                }
            } else {
                doc.blocks.append(.paragraph(paragraph(s, content)))
            }
            if lineRange.upperBound >= ns.length {
                // A trailing newline means one more, empty paragraph.
                if lineRange.length > 0, ns.character(at: lineRange.upperBound - 1) == 10 {
                    doc.blocks.append(.paragraph(Paragraph()))
                }
                break
            }
            location = lineRange.upperBound
        }
        if doc.blocks.isEmpty { doc.blocks = [.paragraph(Paragraph())] }
        return doc
    }

    private static func paragraph(_ s: NSAttributedString, _ range: NSRange) -> Paragraph {
        var p = Paragraph()
        guard range.length > 0 else { return p }
        let first = s.attributes(at: range.location, effectiveRange: nil)
        p.styleId = first[styleKey] as? String
        p.leftIndentTwips = first[indentKey] as? Int
        if let l = first[listKey] as? String {
            let parts = l.split(separator: ":").compactMap { Int($0) }
            if parts.count == 2 { p.numberingId = parts[0]; p.listLevel = parts[1] }
        }
        if let ps = first[.paragraphStyle] as? NSParagraphStyle {
            switch ps.alignment {
            case .center: p.alignment = .center
            case .right: p.alignment = .right
            case .justified: p.alignment = .both
            default: p.alignment = nil
            }
        }
        var body = range
        // Drop the visual list marker that `paragraph(_:)` inserted.
        if p.numberingId != nil {
            let text = (s.string as NSString).substring(with: range)
            if text.hasPrefix("•\t") || text.hasPrefix("–\t") { body.location += 2; body.length -= 2 }
        }
        guard body.length > 0 else { return p }
        s.enumerateAttributes(in: body) { a, r, _ in
            p.runs += runs(a, (s.string as NSString).substring(with: r))
        }
        p.normalize()
        return p
    }

    /// One attribute range becomes one run, or one run per picture.
    private static func runs(_ a: [NSAttributedString.Key: Any], _ text: String) -> [Run] {
        var run = Run(text: text)
        if let f = a[.font] as? UIFont {
            let t = f.fontDescriptor.symbolicTraits
            run.bold = t.contains(.traitBold)
            run.italic = t.contains(.traitItalic)
            run.halfPoints = Int((f.pointSize * 2).rounded())
            if !f.familyName.hasPrefix(".") { run.font = f.familyName }
        }
        if let v = a[vertKey] as? String {
            let parts = v.split(separator: "|", maxSplits: 1).map(String.init)
            run.verticalAlign = parts.first
            run.halfPoints = parts.count > 1 ? Int(parts[1]) : nil
        }
        run.underline = (a[.underlineStyle] as? Int ?? 0) != 0
        run.strike = (a[.strikethroughStyle] as? Int ?? 0) != 0
        if let c = a[.foregroundColor] as? UIColor, c != UIColor.label { run.color = c.hexString }
        if let c = a[.backgroundColor] as? UIColor {
            run.highlight = highlightColors.first { $0.value.hexString == c.hexString }?.key ?? "yellow"
        }
        if let l = a[.link] { run.link = (l as? URL)?.absoluteString ?? l as? String }
        if let n = a[noteKey] as? String {
            run.note = NoteRef(id: Int(n.split(separator: ":")[0]) ?? 1, endnote: n.hasSuffix(":e"))
        }
        run.commentId = a[commentKey] as? Int
        if let r = a[revKey] as? String {
            let parts = r.components(separatedBy: "|")
            if parts.count >= 3 {
                run.revision = Revision(kind: parts[0] == "i" ? .insert : .delete, author: parts[1], date: parts[2...].joined(separator: "|"))
            }
        }
        if let f = a[fieldKey] as? String, let bar = f.firstIndex(of: "|"), let id = Int(f[..<bar]) {
            run.field = FieldRef(id: id, instruction: String(f[f.index(after: bar)...]))
        }
        if let m = a[mathKey] as? String {
            run.mathXML = m
            run.font = "Cambria Math"
        }
        if let att = a[.attachment] as? NSTextAttachment {
            // Each object character is one picture.
            var image: InlineImage?
            if let ia = att as? ImageAttachment {
                image = ia.inline
            } else if let img = att.image ?? att.contents.flatMap(UIImage.init(data:)), let png = img.pngData() {
                image = InlineImage(data: png, ext: "png", widthEMU: Int(img.size.width * 12700), heightEMU: Int(img.size.height * 12700))
            }
            guard let image else { return [] }
            run.text = Run.objectCharacter
            run.image = image
            if att.bounds.width > 0 {
                run.image?.widthEMU = Int(att.bounds.width * 12700)
                run.image?.heightEMU = Int(att.bounds.height * 12700)
            }
            return Array(repeating: run, count: max(1, (text as NSString).length))
        }
        return [run]
    }
}

/// OOXML highlight names (a fixed palette in Word) and their screen colours.
let highlightColors: [String: UIColor] = [
    "yellow": UIColor(red: 1, green: 1, blue: 0, alpha: 1),
    "green": UIColor(red: 0, green: 1, blue: 0, alpha: 1),
    "cyan": UIColor(red: 0, green: 1, blue: 1, alpha: 1),
    "magenta": UIColor(red: 1, green: 0, blue: 1, alpha: 1),
    "lightGray": UIColor(red: 0.75, green: 0.75, blue: 0.75, alpha: 1),
]

extension UIColor {
    convenience init?(hex: String) {
        guard hex.count == 6, let v = UInt32(hex, radix: 16) else { return nil }
        self.init(red: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                  blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }

    var hexString: String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        getRed(&r, green: &g, blue: &b, alpha: &a)
        return String(format: "%02X%02X%02X", Int(r * 255), Int(g * 255), Int(b * 255))
    }
}
