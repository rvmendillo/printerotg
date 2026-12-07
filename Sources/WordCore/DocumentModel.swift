import Foundation

/// Paragraph alignment as stored in OOXML `w:jc`.
public enum Alignment: String, Equatable, Sendable {
    case left, center, right, both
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

    func sameFormat(as other: Run) -> Bool {
        bold == other.bold && italic == other.italic && underline == other.underline &&
            strike == other.strike && halfPoints == other.halfPoints && font == other.font && color == other.color &&
            highlight == other.highlight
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
    public var marginTwips = 1440   // 1 in on all sides
    public var landscape = false
    public init() {}

    public static var a4: PageSetup {
        var p = PageSetup()
        p.widthTwips = 11906
        p.heightTwips = 16838
        return p
    }
}

public struct WordDocument: Equatable, Sendable {
    public var blocks: [Block]
    public var page: PageSetup
    public var title: String?
    public var author: String?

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
}
