import Foundation

// MARK: - CSV

/// RFC 4180 CSV with quoted fields; also accepts ";" and tab separators.
public enum CSV {
    public static func parse(_ text: String) -> [[String]] {
        let firstLine = text.prefix { $0 != "\n" && $0 != "\r" }
        let sep: Character = [",", ";", "\t"].max { a, b in firstLine.filter { $0 == a }.count < firstLine.filter { $0 == b }.count } ?? ","
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var quoted = false
        var it = Array(text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n"))
        if it.first == "\u{FEFF}" { it.removeFirst() }
        var i = 0
        while i < it.count {
            let c = it[i]
            if quoted {
                if c == "\"" {
                    if i + 1 < it.count, it[i + 1] == "\"" { field.append("\""); i += 1 } else { quoted = false }
                } else { field.append(c) }
            } else if c == "\"" && field.isEmpty {
                quoted = true
            } else if c == sep {
                row.append(field); field = ""
            } else if c == "\n" {
                row.append(field); field = ""
                if !(row.count == 1 && row[0].isEmpty) { rows.append(row) }
                row = []
            } else {
                field.append(c)
            }
            i += 1
        }
        if !field.isEmpty || !row.isEmpty { row.append(field); rows.append(row) }
        return rows
    }

    /// First row is the header; returns one dictionary per record.
    public static func records(_ text: String) -> (fields: [String], records: [[String: String]]) {
        let rows = parse(text)
        guard let header = rows.first else { return ([], []) }
        let fields = header.map { $0.trimmingCharacters(in: .whitespaces) }
        let recs = rows.dropFirst().map { r in
            Dictionary(fields.enumerated().map { ($1, $0 < r.count ? r[$0] : "") }, uniquingKeysWith: { a, _ in a })
        }
        return (fields, Array(recs))
    }
}

// MARK: - Mail merge

public enum MailMerge {
    /// The marker a merge field shows in the document, as Word displays it.
    public static func marker(_ field: String) -> String { "«\(field)»" }

    /// Fills «Field» markers once per record; records are separated by page breaks.
    public static func merge(_ template: WordDocument, records: [[String: String]]) -> WordDocument {
        var out = template
        out.blocks = []
        for (i, rec) in records.enumerated() {
            if i > 0 { out.blocks.append(.pageBreak) }
            var copy = template
            copy.mapParagraphs { p in fill(&p, rec) }
            out.blocks += copy.blocks
        }
        if out.blocks.isEmpty { out.blocks = template.blocks }
        return out
    }

    static func fill(_ p: inout Paragraph, _ rec: [String: String]) {
        guard p.text.contains("«") else { return }
        // Fields usually sit inside one run; Word's MERGEFIELD results do.
        for i in p.runs.indices {
            var t = p.runs[i].text
            for (k, v) in rec { t = t.replacingOccurrences(of: marker(k), with: v) }
            p.runs[i].text = t
            if p.runs[i].field?.instruction.uppercased().contains("MERGEFIELD") == true { p.runs[i].field = nil }
        }
        // A marker split across runs: merge the paragraph into its first run's format.
        if p.text.contains("«"), rec.keys.contains(where: { p.text.contains(marker($0)) }) {
            var t = p.text
            for (k, v) in rec { t = t.replacingOccurrences(of: marker(k), with: v) }
            var r = p.runs[0]
            r.text = t
            p.runs = [r]
        }
    }
}

// MARK: - Compare

public enum Compare {
    /// Shows how `revised` differs from `original` as tracked changes.
    public static func compare(original: WordDocument, revised: WordDocument, author: String, date: String) -> WordDocument {
        let a = original.allParagraphs, b = revised.allParagraphs
        let ins = Revision(kind: .insert, author: author, date: date)
        let del = Revision(kind: .delete, author: author, date: date)
        var out = revised
        out.blocks = []
        var pendingDel: [Paragraph] = []

        func mark(_ p: Paragraph, _ r: Revision) -> Paragraph {
            var p = p
            for i in p.runs.indices { p.runs[i].revision = r }
            return p
        }
        func flushDeletes() {
            for p in pendingDel { out.blocks.append(.paragraph(mark(p, del))) }
            pendingDel = []
        }
        for op in diff(a.map(\.text), b.map(\.text)) {
            switch op {
            case .same(let i, let j):
                flushDeletes()
                _ = i
                out.blocks.append(.paragraph(b[j]))
            case .delete(let i):
                pendingDel.append(a[i])
            case .insert(let j):
                if let old = pendingDel.first {
                    // A changed paragraph: show word-level changes inside it.
                    pendingDel.removeFirst()
                    out.blocks.append(.paragraph(wordDiff(old, b[j], ins, del)))
                } else {
                    out.blocks.append(.paragraph(mark(b[j], ins)))
                }
            }
        }
        flushDeletes()
        return out
    }

    static func wordDiff(_ old: Paragraph, _ new: Paragraph, _ ins: Revision, _ del: Revision) -> Paragraph {
        let x = tokens(old.text), y = tokens(new.text)
        var p = new
        p.runs = []
        let base = new.runs.first ?? old.runs.first ?? Run(text: "")
        func add(_ s: String, _ r: Revision?) {
            var run = base
            run.text = s
            run.revision = r
            run.image = nil; run.note = nil; run.mathXML = nil
            p.runs.append(run)
        }
        for op in diff(x, y) {
            switch op {
            case .same(_, let j): add(y[j], nil)
            case .delete(let i): add(x[i], del)
            case .insert(let j): add(y[j], ins)
            }
        }
        p.normalize()
        return p
    }

    /// Words with their following spaces, so joining tokens restores the text.
    static func tokens(_ s: String) -> [String] {
        var out: [String] = []
        var cur = ""
        var inSpace = false
        for ch in s {
            let space = ch == " " || ch == "\t"
            if !space && inSpace { out.append(cur); cur = "" }
            cur.append(ch)
            inSpace = space
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }

    enum Op: Equatable { case same(Int, Int), delete(Int), insert(Int) }

    /// Longest-common-subsequence diff; deletions come before insertions.
    static func diff(_ a: [String], _ b: [String]) -> [Op] {
        let n = a.count, m = b.count
        guard n * m <= 4_000_000 else {
            return (0..<n).map { .delete($0) } + (0..<m).map { .insert($0) }
        }
        var l = [[Int]](repeating: [Int](repeating: 0, count: m + 1), count: n + 1)
        if n > 0 && m > 0 {
            for i in stride(from: n - 1, through: 0, by: -1) {
                for j in stride(from: m - 1, through: 0, by: -1) {
                    l[i][j] = a[i] == b[j] ? l[i + 1][j + 1] + 1 : max(l[i + 1][j], l[i][j + 1])
                }
            }
        }
        var ops: [Op] = []
        var i = 0, j = 0
        while i < n || j < m {
            if i < n, j < m, a[i] == b[j] { ops.append(.same(i, j)); i += 1; j += 1 }
            else if i < n, j >= m || l[i + 1][j] >= l[i][j + 1] { ops.append(.delete(i)); i += 1 }
            else { ops.append(.insert(j)); j += 1 }
        }
        return ops
    }
}

// MARK: - Envelopes and labels

public enum Mailings {
    public struct EnvelopeSize: Equatable, Sendable {
        public var name: String
        public var width: Int, height: Int   // twips, landscape
        public static let all = [
            EnvelopeSize(name: "#10 (4.125 × 9.5 in)", width: 13680, height: 5940),
            EnvelopeSize(name: "DL (110 × 220 mm)", width: 12474, height: 6237),
            EnvelopeSize(name: "C5 (162 × 229 mm)", width: 12984, height: 9185),
            EnvelopeSize(name: "C6 (114 × 162 mm)", width: 9185, height: 6463),
        ]
    }

    public static func envelope(delivery: String, returnAddress: String, size: EnvelopeSize) -> WordDocument {
        var doc = WordDocument()
        doc.page.widthTwips = min(size.width, size.height)
        doc.page.heightTwips = max(size.width, size.height)
        doc.page.landscape = true
        doc.page.marginTop = 360; doc.page.marginLeft = 360; doc.page.marginRight = 360; doc.page.marginBottom = 360
        for line in returnAddress.components(separatedBy: "\n") {
            doc.blocks.append(.paragraph(Paragraph(runs: line.isEmpty ? [] : [Run(text: line, halfPoints: 20)])))
        }
        for _ in 0..<5 { doc.blocks.append(.paragraph(Paragraph())) }
        for line in delivery.components(separatedBy: "\n") {
            var p = Paragraph(runs: line.isEmpty ? [] : [Run(text: line, halfPoints: 24)])
            p.leftIndentTwips = size.width * 2 / 5
            doc.blocks.append(.paragraph(p))
        }
        return doc
    }

    public struct LabelLayout: Equatable, Sendable {
        public var name: String
        public var page: (Int, Int)
        public var columns: Int, rows: Int
        public var labelWidth: Int, labelHeight: Int
        public var top: Int, side: Int
        public static func == (a: Self, b: Self) -> Bool { a.name == b.name }

        public static let all = [
            LabelLayout(name: "Avery 5160 / 8160 (30 per sheet, Letter)", page: (12240, 15840), columns: 3, rows: 10,
                        labelWidth: 3780, labelHeight: 1440, top: 720, side: 270),
            LabelLayout(name: "Avery 5163 (10 per sheet, Letter)", page: (12240, 15840), columns: 2, rows: 5,
                        labelWidth: 5760, labelHeight: 2880, top: 720, side: 360),
            LabelLayout(name: "Avery L7160 (21 per sheet, A4)", page: (11906, 16838), columns: 3, rows: 7,
                        labelWidth: 3600, labelHeight: 2160, top: 878, side: 340),
            LabelLayout(name: "Avery L7163 (14 per sheet, A4)", page: (11906, 16838), columns: 2, rows: 7,
                        labelWidth: 5618, labelHeight: 2160, top: 878, side: 335),
        ]
    }

    /// A sheet of labels: the same text on every label, or one record per label.
    public static func labels(_ texts: [String], layout: LabelLayout) -> WordDocument {
        var doc = WordDocument()
        doc.page.widthTwips = layout.page.0
        doc.page.heightTwips = layout.page.1
        doc.page.marginTop = layout.top
        doc.page.marginBottom = 0
        doc.page.marginLeft = layout.side
        doc.page.marginRight = 0
        let perPage = layout.columns * layout.rows
        let all = texts.count == 1 ? Array(repeating: texts[0], count: perPage) : texts
        var start = 0
        repeat {
            let slice = Array(all[start..<min(all.count, start + perPage)])
            var rows: [[TableCell]] = []
            for r in 0..<layout.rows {
                rows.append((0..<layout.columns).map { c in
                    let i = r * layout.columns + c
                    let text = i < slice.count ? slice[i] : ""
                    return TableCell(paragraphs: text.components(separatedBy: "\n").map {
                        Paragraph(runs: $0.isEmpty ? [] : [Run(text: $0, halfPoints: 20)])
                    })
                })
            }
            var t = Table(rows: rows)
            t.columnWidths = Array(repeating: layout.labelWidth, count: layout.columns)
            t.rowHeight = layout.labelHeight
            t.borders = false
            if start > 0 { doc.blocks.append(.pageBreak) }
            doc.blocks.append(.table(t))
            start += perPage
        } while start < all.count
        return doc
    }
}
