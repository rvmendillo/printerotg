import Foundation

/// Paragraph alignment as stored in OOXML `w:jc`.
public enum Alignment: String, Equatable, Sendable {
    case left, center, right, both
}

/// A picture placed inline in the text (`w:drawing` / `wp:inline`).
public struct InlineImage: Equatable, Sendable {
    public var data: Data
    /// File extension of the media part: "png", "jpeg", "gif"…
    public var ext: String
    /// Size in EMU (914400 per inch, 12700 per point). 0 means "natural size".
    public var widthEMU: Int
    public var heightEMU: Int
    public init(data: Data, ext: String, widthEMU: Int, heightEMU: Int) {
        self.data = data
        self.ext = ext
        self.widthEMU = widthEMU
        self.heightEMU = heightEMU
    }
}

/// A tracked change (`w:ins` / `w:del`).
public struct Revision: Equatable, Sendable {
    public enum Kind: String, Sendable { case insert, delete }
    public var kind: Kind
    public var author: String
    /// ISO 8601, as OOXML stores it.
    public var date: String
    public init(kind: Kind, author: String, date: String) {
        self.kind = kind
        self.author = author
        self.date = date
    }
}

/// A field (`w:fldSimple` or `w:fldChar` … `w:instrText`) whose result is the
/// text of the runs that carry it. `id` groups runs of one field instance,
/// which may span paragraphs (a table of contents does).
public struct FieldRef: Equatable, Sendable {
    public var id: Int
    public var instruction: String
    public init(id: Int, instruction: String) {
        self.id = id
        self.instruction = instruction
    }
}

/// A footnote or endnote reference mark in the text.
public struct NoteRef: Equatable, Sendable {
    public var id: Int
    public var endnote: Bool
    public init(id: Int, endnote: Bool = false) {
        self.id = id
        self.endnote = endnote
    }
}

/// A run of text with uniform character formatting (`w:r`).
public struct Run: Equatable, Sendable {
    public var text: String
    public var bold = false
    public var italic = false
    public var underline = false
    public var strike = false
    /// Font size in half-points, as OOXML stores it (`w:sz`). 24 = 12 pt.
    public var halfPoints: Int?
    public var font: String?
    /// RGB hex without `#`, e.g. "FF0000".
    public var color: String?
    /// Highlight colour name as OOXML `w:highlight` stores it, e.g. "yellow".
    public var highlight: String?
    /// "superscript" or "subscript" (`w:vertAlign`).
    public var verticalAlign: String?
    /// External hyperlink target.
    public var link: String?
    /// When set, the run is a picture and `text` is U+FFFC.
    public var image: InlineImage?
    /// When set, the run is a footnote/endnote mark.
    public var note: NoteRef?
    /// Id of the comment whose range contains this run.
    public var commentId: Int?
    public var revision: Revision?
    public var field: FieldRef?
    /// Office Math: the original OMML, written back unchanged while the text
    /// is unchanged. Text-only equations have `mathXML == ""`.
    public var mathXML: String?

    public init(text: String, bold: Bool = false, italic: Bool = false, underline: Bool = false,
                strike: Bool = false, halfPoints: Int? = nil, font: String? = nil, color: String? = nil,
                highlight: String? = nil) {
        self.text = text
        self.bold = bold
        self.italic = italic
        self.underline = underline
        self.strike = strike
        self.halfPoints = halfPoints
        self.font = font
        self.color = color
        self.highlight = highlight
    }

    public static let objectCharacter = "\u{FFFC}"

    func sameFormat(as other: Run) -> Bool {
        image == nil && other.image == nil && note == nil && other.note == nil && mathXML == nil && other.mathXML == nil &&
            bold == other.bold && italic == other.italic && underline == other.underline &&
            strike == other.strike && halfPoints == other.halfPoints && font == other.font && color == other.color &&
            highlight == other.highlight && verticalAlign == other.verticalAlign && link == other.link &&
            commentId == other.commentId && revision == other.revision && field == other.field
    }
}

public struct Paragraph: Equatable, Sendable {
    public var runs: [Run]
    /// Style id from styles.xml, e.g. "Heading1".
    public var styleId: String?
    public var alignment: Alignment?
    /// When set, the paragraph is a list item (`w:numPr`).
    public var numberingId: Int?
    public var listLevel: Int = 0
    /// Left indent in twips (`w:ind w:left`).
    public var leftIndentTwips: Int?

    public init(runs: [Run] = [], styleId: String? = nil, alignment: Alignment? = nil,
                numberingId: Int? = nil, listLevel: Int = 0) {
        self.runs = runs
        self.styleId = styleId
        self.alignment = alignment
        self.numberingId = numberingId
        self.listLevel = listLevel
    }

    public var text: String { runs.map(\.text).joined() }

    /// Merges adjacent runs with identical formatting.
    public mutating func normalize() {
        var merged: [Run] = []
        for run in runs where !run.text.isEmpty {
            if let last = merged.last, last.sameFormat(as: run) {
                merged[merged.count - 1].text += run.text
            } else {
                merged.append(run)
            }
        }
        runs = merged
    }
}

public struct TableCell: Equatable, Sendable {
    public var paragraphs: [Paragraph]
    public init(paragraphs: [Paragraph]) { self.paragraphs = paragraphs }
}

public struct Table: Equatable, Sendable {
    public var rows: [[TableCell]]
    /// Fixed column widths in twips; nil = automatic.
    public var columnWidths: [Int]?
    /// Exact row height in twips; nil = automatic.
    public var rowHeight: Int?
    public var borders = true
    public init(rows: [[TableCell]]) { self.rows = rows }
}

public enum Block: Equatable, Sendable {
    case paragraph(Paragraph)
    case table(Table)
    case pageBreak
}

/// Page setup in twentieths of a point (twips), as OOXML `w:sectPr` stores it.
public struct PageSetup: Equatable, Sendable {
    public var widthTwips = 12240   // 8.5 in (Letter)
    public var heightTwips = 15840  // 11 in
    public var marginTop = 1440
    public var marginBottom = 1440
    public var marginLeft = 1440
    public var marginRight = 1440
    public var landscape = false
    /// Newspaper columns (`w:cols w:num`).
    public var columns = 1
    public var lineNumbers = false
    public var pageBorders = false
    public init() {}

    /// The left margin; setting it sets all four margins.
    public var marginTwips: Int {
        get { marginLeft }
        set { marginTop = newValue; marginBottom = newValue; marginLeft = newValue; marginRight = newValue }
    }

    public static var a4: PageSetup {
        var p = PageSetup()
        p.widthTwips = 11906
        p.heightTwips = 16838
        return p
    }

    /// Common paper sizes, in twips (portrait width × height).
    public static let paperSizes: [(name: String, width: Int, height: Int)] = [
        ("Letter (8.5 × 11 in)", 12240, 15840),
        ("Legal (8.5 × 14 in)", 12240, 20160),
        ("Executive (7.25 × 10.5 in)", 10440, 15120),
        ("Tabloid (11 × 17 in)", 15840, 24480),
        ("A3 (297 × 420 mm)", 16838, 23811),
        ("A4 (210 × 297 mm)", 11906, 16838),
        ("A5 (148 × 210 mm)", 8391, 11906),
        ("A6 (105 × 148 mm)", 5953, 8391),
        ("B5 JIS (182 × 257 mm)", 10319, 14571),
        ("B5 ISO (176 × 250 mm)", 9979, 14175),
        ("Folio (8.5 × 13 in)", 12240, 18720),
        ("Photo 4 × 6 in", 5760, 8640),
        ("Photo 5 × 7 in", 7200, 10080),
        ("Envelope #10 (4.125 × 9.5 in)", 5940, 13680),
        ("Envelope DL (110 × 220 mm)", 6237, 12474),
        ("Envelope C5 (162 × 229 mm)", 9185, 12984),
    ]

    /// The name of the paper size, or nil for a custom size.
    public var paperName: String? {
        let w = Swift.min(widthTwips, heightTwips), h = Swift.max(widthTwips, heightTwips)
        return Self.paperSizes.first { abs($0.width - w) <= 20 && abs($0.height - h) <= 20 }?.name
    }
}

public struct Footnote: Equatable, Sendable {
    public var id: Int
    public var text: String
    public init(id: Int, text: String) { self.id = id; self.text = text }
}

public struct Comment: Equatable, Sendable {
    public var id: Int
    public var author: String
    public var date: String
    public var text: String
    public init(id: Int, author: String, date: String, text: String) {
        self.id = id; self.author = author; self.date = date; self.text = text
    }
}

/// A bibliography source, stored like Word's source manager (`b:Source`).
public struct Source: Equatable, Sendable {
    public var tag: String
    public var author: String
    public var title: String
    public var year: String
    public var publisher: String
    public init(tag: String, author: String, title: String, year: String, publisher: String = "") {
        self.tag = tag; self.author = author; self.title = title; self.year = year; self.publisher = publisher
    }

    /// "Author (Year). Title. Publisher." (APA-like).
    public var reference: String {
        var s = "\(author) (\(year.isEmpty ? "n.d." : year)). \(title)."
        if !publisher.isEmpty { s += " \(publisher)." }
        return s
    }

    public var citation: String { "(\(author.components(separatedBy: ",").first ?? author), \(year.isEmpty ? "n.d." : year))" }
}

public struct WordDocument: Equatable, Sendable {
    public var blocks: [Block]
    public var page: PageSetup
    public var title: String?
    public var author: String?
    public var header: String?
    public var footer: String?
    /// "Page N" in the footer, as a PAGE field.
    public var pageNumbers = false
    public var watermark: String?
    public var hyphenation = false
    public var trackChanges = false
    public var footnotes: [Footnote] = []
    public var comments: [Comment] = []
    public var sources: [Source] = []
    /// Relationship ids of the default header and footer while reading; nil afterwards.
    var headerRelId: String?
    var footerRelId: String?

    public init(blocks: [Block] = [], page: PageSetup = PageSetup(), title: String? = nil, author: String? = nil) {
        self.blocks = blocks
        self.page = page
        self.title = title
        self.author = author
    }

    public var plainText: String {
        blocks.compactMap { block -> String? in
            switch block {
            case .paragraph(let p): return p.text
            case .table(let t): return t.rows.map { $0.map { $0.paragraphs.map(\.text).joined(separator: "\n") }.joined(separator: "\t") }.joined(separator: "\n")
            case .pageBreak: return "\u{0C}"
            }
        }.joined(separator: "\n")
    }

    /// Every paragraph, including those in table cells, in document order.
    public var allParagraphs: [Paragraph] {
        blocks.flatMap { b -> [Paragraph] in
            switch b {
            case .paragraph(let p): return [p]
            case .table(let t): return t.rows.flatMap { $0.flatMap(\.paragraphs) }
            case .pageBreak: return []
            }
        }
    }

    /// Applies `f` to every paragraph, including those in table cells.
    public mutating func mapParagraphs(_ f: (inout Paragraph) -> Void) {
        for i in blocks.indices {
            switch blocks[i] {
            case .paragraph(var p): f(&p); blocks[i] = .paragraph(p)
            case .table(var t):
                for r in t.rows.indices { for c in t.rows[r].indices { for k in t.rows[r][c].paragraphs.indices { f(&t.rows[r][c].paragraphs[k]) } } }
                blocks[i] = .table(t)
            case .pageBreak: break
            }
        }
    }

    /// Keeps tracked changes as final text: insertions stay, deletions go.
    public mutating func acceptAllRevisions() {
        mapParagraphs { p in
            p.runs = p.runs.compactMap { r in
                guard let rev = r.revision else { return r }
                if rev.kind == .delete { return nil }
                var r = r; r.revision = nil; return r
            }
            p.normalize()
        }
    }

    /// Undoes tracked changes: insertions go, deletions stay.
    public mutating func rejectAllRevisions() {
        mapParagraphs { p in
            p.runs = p.runs.compactMap { r in
                guard let rev = r.revision else { return r }
                if rev.kind == .insert { return nil }
                var r = r; r.revision = nil; return r
            }
            p.normalize()
        }
    }
}
