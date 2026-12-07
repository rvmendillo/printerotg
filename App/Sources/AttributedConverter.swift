import UIKit
import WordCore

/// Converts between the WordCore model and NSAttributedString for UITextView.
/// Paragraph style id, list info and tables ride along as custom attributes so
/// editing text does not lose them.
enum AttributedConverter {
    static let styleKey = NSAttributedString.Key("wc.styleId")
    static let listKey = NSAttributedString.Key("wc.list")       // "numId:level"
    static let pageBreak = "\u{0C}"

    static func attributed(from doc: WordDocument) -> NSAttributedString {
        let out = NSMutableAttributedString()
        for (i, block) in doc.blocks.enumerated() {
            switch block {
            case .paragraph(let p): out.append(paragraph(p))
            case .pageBreak: out.append(NSAttributedString(string: pageBreak))
            case .table(let t):
                // Tables edit as tab-separated rows; structure is rebuilt on save.
                let text = t.rows.map { $0.map { $0.paragraphs.map(\.text).joined(separator: " ") }.joined(separator: "\t") }
                    .joined(separator: "\n")
                out.append(NSAttributedString(string: text, attributes: [.font: font(for: Run(text: ""), style: nil),
                                                                         styleKey: "wc.table"]))
            }
            if i < doc.blocks.count - 1 { out.append(NSAttributedString(string: "\n")) }
        }
        return out
    }

    private static func paragraph(_ p: Paragraph) -> NSAttributedString {
        let ps = NSMutableParagraphStyle()
        switch p.alignment {
        case .center: ps.alignment = .center
        case .right: ps.alignment = .right
        case .both: ps.alignment = .justified
        default: ps.alignment = .natural
        }
        ps.paragraphSpacing = 8
        if p.numberingId != nil { ps.headIndent = 36 + CGFloat(p.listLevel) * 18; ps.firstLineHeadIndent = ps.headIndent - 18 }
        var base: [NSAttributedString.Key: Any] = [.paragraphStyle: ps]
        if let s = p.styleId { base[styleKey] = s }
        if let n = p.numberingId { base[listKey] = "\(n):\(p.listLevel)" }
        let s = NSMutableAttributedString()
        if p.numberingId != nil {
            s.append(NSAttributedString(string: p.numberingId == 1 ? "•\t" : "–\t", attributes: base))
        }
        for r in p.runs {
            var a = base
            a[.font] = font(for: r, style: p.styleId)
            if r.underline { a[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            if r.strike { a[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let h = r.highlight, let c = highlightColors[h] { a[.backgroundColor] = c }
            if let c = r.color, let ui = UIColor(hex: c) { a[.foregroundColor] = ui } else { a[.foregroundColor] = UIColor.label }
            s.append(NSAttributedString(string: r.text, attributes: a))
        }
        if p.runs.isEmpty { s.append(NSAttributedString(string: "", attributes: base)) }
        return s
    }

    static func font(for r: Run, style: String?) -> UIFont {
        var size = CGFloat(r.halfPoints ?? 22) / 2
        var bold = r.bold
        if r.halfPoints == nil {
            switch style {
            case "Title": size = 28
            case "Heading1": size = 16; bold = true
            case "Heading2": size = 13; bold = true
            default: break
            }
        }
        var f = r.font.flatMap { UIFont(name: $0, size: size) } ?? UIFont.systemFont(ofSize: size)
        var traits: UIFontDescriptor.SymbolicTraits = []
        if bold { traits.insert(.traitBold) }
        if r.italic { traits.insert(.traitItalic) }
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
            var run = Run(text: (s.string as NSString).substring(with: r))
            if let f = a[.font] as? UIFont {
                let t = f.fontDescriptor.symbolicTraits
                run.bold = t.contains(.traitBold)
                run.italic = t.contains(.traitItalic)
                run.halfPoints = Int((f.pointSize * 2).rounded())
                if !f.familyName.hasPrefix(".") { run.font = f.familyName }
            }
            run.underline = (a[.underlineStyle] as? Int ?? 0) != 0
            run.strike = (a[.strikethroughStyle] as? Int ?? 0) != 0
            if let c = a[.foregroundColor] as? UIColor, c != UIColor.label { run.color = c.hexString }
            if let c = a[.backgroundColor] as? UIColor {
                run.highlight = highlightColors.first { $0.value.hexString == c.hexString }?.key ?? "yellow"
            }
            p.runs.append(run)
        }
        p.normalize()
        return p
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
