import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

public enum DocxError: Error, Equatable {
    case missingMainDocument
    case xml(String)
}

/// A loaded OOXML package. Keeps every original part so saving preserves
/// styles, numbering, themes, endnotes and features this editor does not model.
public struct DocxPackage: Sendable {
    public var document: WordDocument
    public var originalParts: [String: [UInt8]]
    public var partOrder: [String]
    public var mainPart: String
}

/// One package relationship (`Relationship` in a .rels part).
struct Rel {
    var id: String
    var type: String
    var target: String
    var external: Bool
    /// The type's last path component, e.g. "image", "hyperlink", "header".
    var kind: String { String(type.split(separator: "/").last ?? "") }
}

enum Package {
    /// The .rels part that belongs to `part`, e.g. word/_rels/document.xml.rels.
    static func relsPath(for part: String) -> String {
        let dir = (part as NSString).deletingLastPathComponent
        let file = (part as NSString).lastPathComponent
        return dir.isEmpty ? "_rels/\(file).rels" : "\(dir)/_rels/\(file).rels"
    }

    /// Resolves a relationship target against the part that owns it.
    static func resolve(_ target: String, from part: String) -> String {
        if target.hasPrefix("/") { return String(target.dropFirst()) }
        var parts = (part as NSString).deletingLastPathComponent.split(separator: "/").map(String.init)
        for seg in target.split(separator: "/") {
            if seg == ".." { if !parts.isEmpty { parts.removeLast() } } else if seg != "." { parts.append(String(seg)) }
        }
        return parts.joined(separator: "/")
    }

    static func rels(_ xml: [UInt8]?) -> [Rel] {
        guard let xml else { return [] }
        let d = RelsDelegate()
        let p = XMLParser(data: Data(xml))
        p.delegate = d
        _ = p.parse()
        return d.rels
    }

    private final class RelsDelegate: NSObject, XMLParserDelegate {
        var rels: [Rel] = []
        func parser(_ p: XMLParser, didStartElement n: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String] = [:]) {
            guard n.hasSuffix("Relationship"), let id = a["Id"], let t = a["Target"] else { return }
            rels.append(Rel(id: id, type: a["Type"] ?? "", target: t, external: a["TargetMode"] == "External"))
        }
    }
}

public enum DocxReader {
    public static func read(_ data: Data) throws -> DocxPackage {
        let zip = try ZipArchive(data: data)
        let main = mainDocumentPath(zip) ?? "word/document.xml"
        guard let xml = zip.entries[main] else { throw DocxError.missingMainDocument }
        let rels = Package.rels(zip.entries[Package.relsPath(for: main)])
        var media: [String: InlineImage] = [:]
        var links: [String: String] = [:]
        for r in rels {
            switch r.kind {
            case "image" where !r.external:
                let path = Package.resolve(r.target, from: main)
                if let bytes = zip.entries[path] {
                    let ext = (path as NSString).pathExtension.lowercased()
                    media[r.id] = InlineImage(data: Data(bytes), ext: ext == "jpg" ? "jpeg" : ext, widthEMU: 0, heightEMU: 0)
                }
            case "hyperlink": links[r.id] = r.target
            default: break
            }
        }
        var doc: WordDocument
        do {
            doc = try parseDocumentXML(Data(xml), media: media, links: links)
        } catch {
            // Damaged XML: recover the text rather than refusing the file.
            doc = recoverText(xml)
            if doc.blocks.isEmpty { throw error }
        }
        func part(_ id: String?) -> [UInt8]? {
            guard let id, let r = rels.first(where: { $0.id == id }) else { return nil }
            return zip.entries[Package.resolve(r.target, from: main)]
        }
        func partOfKind(_ kind: String) -> [UInt8]? {
            rels.first { $0.kind == kind }.flatMap { zip.entries[Package.resolve($0.target, from: main)] }
        }
        if let h = part(doc.headerRelId).map(PartText.parse) {
            doc.header = h.text
            doc.watermark = h.watermark
        }
        if let f = part(doc.footerRelId).map(PartText.parse) {
            doc.footer = f.text
            doc.pageNumbers = f.hasPageField
        }
        if let notes = partOfKind("footnotes").map(PartText.parseNotes) {
            doc.footnotes = notes.filter { $0.special == false }.map { Footnote(id: $0.id, text: $0.text) }
        }
        if let cs = partOfKind("comments").map(PartText.parseNotes) {
            doc.comments = cs.map { Comment(id: $0.id, author: $0.author, date: $0.date, text: $0.text) }
        }
        if let settings = partOfKind("settings") {
            let s = String(decoding: settings, as: UTF8.self)
            doc.hyphenation = Self.flag("autoHyphenation", in: s)
            doc.trackChanges = Self.flag("trackRevisions", in: s)
        }
        for name in zip.order where name.hasPrefix("customXml/item") && !name.contains("Props") {
            if let bytes = zip.entries[name], let sources = SourcesParser.parse(bytes) {
                doc.sources = sources
                break
            }
        }
        if let core = zip.entries["docProps/core.xml"] {
            let props = CorePropsParser.parse(Data(core))
            doc.title = props["title"]
            doc.author = props["creator"]
        }
        doc.headerRelId = nil
        doc.footerRelId = nil
        return DocxPackage(document: doc, originalParts: zip.entries, partOrder: zip.order, mainPart: main)
    }

    /// True when a settings element is present and not switched off.
    static func flag(_ name: String, in xml: String) -> Bool {
        guard let r = xml.range(of: #"<w:\#(name)(\s[^>]*)?/?>"#, options: .regularExpression) else { return false }
        let tag = xml[r]
        return !(tag.contains(#"w:val="false""#) || tag.contains(#"w:val="0""#) || tag.contains(#"w:val="off""#))
    }

    /// Resolves the main part from _rels/.rels so packages that do not use
    /// the default "word/document.xml" name still open.
    static func mainDocumentPath(_ zip: ZipArchive) -> String? {
        Package.rels(zip.entries["_rels/.rels"]).first { $0.kind == "officeDocument" }
            .map { Package.resolve($0.target, from: "") }
    }

    public static func parseDocumentXML(_ data: Data) throws -> WordDocument {
        try parseDocumentXML(data, media: [:], links: [:])
    }

    static func parseDocumentXML(_ data: Data, media: [String: InlineImage], links: [String: String]) throws -> WordDocument {
        let delegate = DocumentXMLDelegate(media: media, links: links)
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = false
        parser.delegate = delegate
        guard parser.parse(), parser.parserError == nil else {
            throw DocxError.xml(parser.parserError?.localizedDescription ?? "parse failed")
        }
        var doc = WordDocument(blocks: delegate.blocks, page: delegate.page)
        doc.headerRelId = delegate.headerRelId
        doc.footerRelId = delegate.footerRelId
        // Number note marks in order of appearance, as Word displays them.
        var foot = 0, end = 0
        doc.mapParagraphs { p in
            for i in p.runs.indices {
                guard let n = p.runs[i].note else { continue }
                if n.endnote { end += 1; p.runs[i].text = Self.roman(end) } else { foot += 1; p.runs[i].text = "\(foot)" }
            }
        }
        return doc
    }

    static func roman(_ n: Int) -> String {
        let table: [(Int, String)] = [(1000, "m"), (900, "cm"), (500, "d"), (400, "cd"), (100, "c"), (90, "xc"),
                                      (50, "l"), (40, "xl"), (10, "x"), (9, "ix"), (5, "v"), (4, "iv"), (1, "i")]
        var n = n, s = ""
        for (v, r) in table { while n >= v { s += r; n -= v } }
        return s
    }

    /// Last-resort text recovery from damaged document XML.
    static func recoverText(_ xml: [UInt8]) -> WordDocument {
        let s = String(decoding: xml, as: UTF8.self)
        var blocks: [Block] = []
        for para in s.components(separatedBy: "</w:p>") {
            var text = ""
            var rest = Substring(para)
            while let r = rest.range(of: #"<w:t(\s[^>]*)?>[^<]*"#, options: .regularExpression) {
                let m = rest[r]
                if let gt = m.firstIndex(of: ">") { text += m[m.index(after: gt)...] }
                rest = rest[r.upperBound...]
            }
            if !text.isEmpty { blocks.append(.paragraph(Paragraph(runs: [Run(text: XMLText.unescape(text))]))) }
        }
        return WordDocument(blocks: blocks)
    }
}

enum XMLText {
    static func unescape(_ s: String) -> String {
        s.replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }
}

private func isOn(_ attrs: [String: String]) -> Bool {
    guard let v = attrs["w:val"] else { return true }
    return !(v == "0" || v == "false" || v == "off" || v == "none")
}

/// Rebuilds XML from parser events, to keep elements this editor does not
/// model (Office Math) byte-for-byte equivalent.
struct XMLCapture {
    var xml = ""
    var depth = 0
    mutating func start(_ name: String, _ a: [String: String]) {
        xml += "<\(name)"
        for (k, v) in a.sorted(by: { $0.key < $1.key }) { xml += " \(k)=\"\(DocxWriter.escape(v))\"" }
        xml += ">"
        depth += 1
    }
    mutating func text(_ s: String) { xml += DocxWriter.escape(s) }
    mutating func end(_ name: String) { xml += "</\(name)>"; depth -= 1 }
}

/// Streaming parser for word/document.xml.
private final class DocumentXMLDelegate: NSObject, XMLParserDelegate {
    var blocks: [Block] = []
    var page = PageSetup()
    var headerRelId: String?
    var footerRelId: String?
    let media: [String: InlineImage]
    let links: [String: String]

    init(media: [String: InlineImage], links: [String: String]) {
        self.media = media
        self.links = links
    }

    private var paragraph: Paragraph?
    private var run: Run?
    private var inRunProps = false
    private var inText = false
    private var text = ""
    /// The current paragraph is the remainder after an inline page break;
    /// if it stays empty it is dropped instead of becoming a blank paragraph.
    private var continuesAfterPageBreak = false

    /// Paragraphs inside text boxes nest inside a paragraph; the outer one is
    /// saved here and the inner ones are placed after it.
    private struct Saved { var paragraph: Paragraph?; var run: Run?; var inRunProps: Bool; var continues: Bool }
    private var stack: [Saved] = []
    private var pendingAfter: [Block] = []

    // Table stack: each level holds rows, current row, current cell paragraphs.
    private struct TableState { var rows: [[TableCell]] = []; var row: [TableCell] = []; var cell: [Paragraph] = []; var widths: [Int] = [] }
    private var tables: [TableState] = []

    // Inline state.
    private var link: String?
    private var revision: Revision?
    private var comments: [Int] = []
    private struct FieldState { var ref: FieldRef; var inResult: Bool }
    private var fields: [FieldState] = []
    private var nextFieldId = 1
    private var inInstr = false
    private var instr = ""
    private var drawing: (rel: String?, cx: Int, cy: Int)?
    private var pict: (rel: String?, w: Int, h: Int)?
    private var skipDepth = 0
    private var math: XMLCapture?
    private var mathText = ""
    private var inMathText = false

    private func emit(_ r: Run) {
        guard paragraph != nil else { return }
        var r = r
        r.link = r.link ?? link
        r.revision = r.revision ?? revision
        if r.commentId == nil { r.commentId = comments.last }
        if r.field == nil, let f = fields.last(where: { $0.inResult }) { r.field = f.ref }
        paragraph?.runs.append(r)
    }

    /// Ends the current run's text so an object can follow it, keeping the run's format.
    private func splitRun() {
        guard var r = run, !r.text.isEmpty else { return }
        emit(r)
        r.text = ""
        run = r
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes a: [String: String] = [:]) {
        if skipDepth > 0 { skipDepth += 1; return }
        if math != nil {
            math!.start(name, a)
            if name == "m:t" { inMathText = true }
            return
        }
        switch name {
        case "mc:Fallback": skipDepth = 1
        case "m:oMathPara", "m:oMath":
            splitRun()
            math = XMLCapture()
            math!.start(name, a)
            mathText = ""
        case "w:tbl": tables.append(TableState())
        case "w:gridCol": if !tables.isEmpty, let w = a["w:w"].flatMap(Int.init) { tables[tables.count - 1].widths.append(w) }
        case "w:tr": if !tables.isEmpty { tables[tables.count - 1].row = [] }
        case "w:tc": if !tables.isEmpty { tables[tables.count - 1].cell = [] }
        case "w:p":
            if paragraph != nil {
                stack.append(Saved(paragraph: paragraph, run: run, inRunProps: inRunProps, continues: continuesAfterPageBreak))
                run = nil
                inRunProps = false
            }
            paragraph = Paragraph(); continuesAfterPageBreak = false
        case "w:pStyle": paragraph?.styleId = a["w:val"]
        case "w:jc":
            if let v = a["w:val"] {
                switch v {
                case "center": paragraph?.alignment = .center
                case "right", "end": paragraph?.alignment = .right
                case "both", "distribute": paragraph?.alignment = .both
                default: paragraph?.alignment = .left
                }
            }
        case "w:ind" where run == nil:
            if let l = (a["w:left"] ?? a["w:start"]).flatMap(Int.init), l != 0 { paragraph?.leftIndentTwips = l }
        case "w:ilvl": paragraph?.listLevel = Int(a["w:val"] ?? "0") ?? 0
        case "w:numId": paragraph?.numberingId = Int(a["w:val"] ?? "")
        case "w:hyperlink":
            if let id = a["r:id"] { link = links[id] } else if let anchor = a["w:anchor"] { link = "#" + anchor }
        case "w:ins", "w:moveTo", "w:del", "w:moveFrom":
            revision = Revision(kind: name == "w:ins" || name == "w:moveTo" ? .insert : .delete,
                                author: a["w:author"] ?? "", date: a["w:date"] ?? "")
        case "w:commentRangeStart": if let id = a["w:id"].flatMap(Int.init) { comments.append(id) }
        case "w:commentRangeEnd": if let id = a["w:id"].flatMap(Int.init) { comments.removeAll { $0 == id } }
        case "w:fldSimple":
            fields.append(FieldState(ref: FieldRef(id: nextFieldId, instruction: a["w:instr"] ?? ""), inResult: true))
            nextFieldId += 1
        case "w:fldChar":
            switch a["w:fldCharType"] {
            case "begin":
                fields.append(FieldState(ref: FieldRef(id: nextFieldId, instruction: ""), inResult: false))
                nextFieldId += 1
            case "separate":
                if !fields.isEmpty { fields[fields.count - 1].inResult = true }
            case "end":
                _ = fields.popLast()
            default: break
            }
        case "w:instrText": inInstr = true; instr = ""
        case "w:r": run = Run(text: "")
        case "w:rPr": inRunProps = run != nil
        case "w:b" where inRunProps: run?.bold = isOn(a)
        case "w:i" where inRunProps: run?.italic = isOn(a)
        case "w:u" where inRunProps: run?.underline = isOn(a)
        case "w:strike" where inRunProps: run?.strike = isOn(a)
        case "w:sz" where inRunProps: run?.halfPoints = Int(a["w:val"] ?? "")
        case "w:rFonts" where inRunProps: run?.font = a["w:ascii"] ?? a["w:hAnsi"]
        case "w:vertAlign" where inRunProps:
            if let v = a["w:val"], v == "superscript" || v == "subscript" { run?.verticalAlign = v }
        case "w:highlight" where inRunProps:
            if let h = a["w:val"], h != "none" { run?.highlight = h }
        case "w:color" where inRunProps:
            if let c = a["w:val"], c != "auto" { run?.color = c.uppercased() }
        case "w:rStyle" where inRunProps:
            // Word's own Hyperlink style is shown with the link itself.
            break
        case "w:t", "w:delText": inText = true; text = ""
        case "w:tab" where run != nil: run?.text += "\t"
        case "w:noBreakHyphen": run?.text += "\u{2011}"
        case "w:cr": run?.text += "\n"
        case "w:br":
            if a["w:type"] == "page" {
                flushParagraphSplitForPageBreak()
            } else {
                run?.text += "\n"
            }
        case "w:footnoteReference", "w:endnoteReference":
            if let id = a["w:id"].flatMap(Int.init) {
                splitRun()
                var r = run ?? Run(text: "")
                r.text = "*"
                r.note = NoteRef(id: id, endnote: name == "w:endnoteReference")
                r.verticalAlign = "superscript"
                emit(r)
            }
        case "w:drawing": splitRun(); drawing = (nil, 0, 0)
        case "wp:extent":
            if drawing != nil {
                drawing!.cx = a["cx"].flatMap(Int.init) ?? 0
                drawing!.cy = a["cy"].flatMap(Int.init) ?? 0
            }
        case "a:blip": if drawing != nil { drawing!.rel = a["r:embed"] ?? a["r:link"] }
        case "w:pict": splitRun(); pict = (nil, 0, 0)
        case "v:shape":
            if pict != nil, let style = a["style"] {
                pict!.w = Self.points(style, "width") * 12700
                pict!.h = Self.points(style, "height") * 12700
            }
        case "v:imagedata": if pict != nil { pict!.rel = a["r:id"] }
        case "w:headerReference" where a["w:type"] == "default" || a["w:type"] == nil: headerRelId = a["r:id"]
        case "w:footerReference" where a["w:type"] == "default" || a["w:type"] == nil: footerRelId = a["r:id"]
        case "w:pgSz":
            let w = a["w:w"].flatMap(Int.init) ?? page.widthTwips
            let h = a["w:h"].flatMap(Int.init) ?? page.heightTwips
            page.widthTwips = min(w, h)
            page.heightTwips = max(w, h)
            page.landscape = a["w:orient"] == "landscape" || w > h
        case "w:pgMar":
            if let m = a["w:top"].flatMap(Int.init) { page.marginTop = abs(m) }
            if let m = a["w:bottom"].flatMap(Int.init) { page.marginBottom = abs(m) }
            if let m = (a["w:left"] ?? a["w:start"]).flatMap(Int.init) { page.marginLeft = m }
            if let m = (a["w:right"] ?? a["w:end"]).flatMap(Int.init) { page.marginRight = m }
        case "w:cols": page.columns = max(1, min(a["w:num"].flatMap(Int.init) ?? 1, 4))
        case "w:lnNumType": page.lineNumbers = true
        case "w:pgBorders": page.pageBorders = true
        default: break
        }
    }

    /// A length in points from a VML style ("width:120pt;height:3in").
    static func points(_ style: String, _ key: String) -> Int {
        for part in style.split(separator: ";") {
            let kv = part.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard kv.count == 2, kv[0] == key else { continue }
            let v = kv[1]
            let num = Double(v.filter { $0.isNumber || $0 == "." }) ?? 0
            if v.hasSuffix("in") { return Int(num * 72) }
            if v.hasSuffix("cm") { return Int(num * 72 / 2.54) }
            if v.hasSuffix("mm") { return Int(num * 72 / 25.4) }
            if v.hasSuffix("px") { return Int(num * 0.75) }
            return Int(num)
        }
        return 0
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if skipDepth > 0 { return }
        if math != nil {
            math!.text(string)
            if inMathText { mathText += string }
            return
        }
        if inText { text += string }
        if inInstr { instr += string }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if skipDepth > 0 { skipDepth -= 1; return }
        if math != nil {
            math!.end(name)
            if name == "m:t" { inMathText = false }
            if math!.depth == 0 {
                var r = Run(text: mathText.isEmpty ? " " : mathText, italic: true, font: "Cambria Math")
                r.mathXML = math!.xml
                emit(r)
                math = nil
            }
            return
        }
        switch name {
        case "w:t", "w:delText": run?.text += text; inText = false
        case "w:instrText":
            inInstr = false
            if let i = fields.indices.last(where: { !fields[$0].inResult }) { fields[i].ref.instruction += instr }
        case "w:rPr": inRunProps = false
        case "w:r":
            if let r = run, !r.text.isEmpty { emit(r) }
            run = nil
        case "w:hyperlink": link = nil
        case "w:ins", "w:moveTo", "w:del", "w:moveFrom": revision = nil
        case "w:fldSimple": _ = fields.popLast()
        case "w:drawing":
            if let d = drawing, let rel = d.rel, var img = media[rel] {
                img.widthEMU = d.cx; img.heightEMU = d.cy
                var r = run ?? Run(text: "")
                r.text = Run.objectCharacter
                r.image = img
                emit(r)
            }
            drawing = nil
        case "w:pict":
            if let p = pict, let rel = p.rel, var img = media[rel] {
                img.widthEMU = p.w; img.heightEMU = p.h
                var r = run ?? Run(text: "")
                r.text = Run.objectCharacter
                r.image = img
                emit(r)
            }
            pict = nil
        case "w:p":
            if var p = paragraph {
                p.normalize()
                if continuesAfterPageBreak && p.runs.isEmpty {
                    // Nothing followed the page break in this paragraph.
                } else if !stack.isEmpty {
                    if tables.isEmpty { pendingAfter.append(.paragraph(p)) } else { tables[tables.count - 1].cell.append(p) }
                } else if tables.isEmpty {
                    blocks.append(.paragraph(p))
                } else {
                    tables[tables.count - 1].cell.append(p)
                }
            }
            paragraph = nil
            if let s = stack.popLast() {
                paragraph = s.paragraph; run = s.run; inRunProps = s.inRunProps; continuesAfterPageBreak = s.continues
            } else if !pendingAfter.isEmpty {
                blocks += pendingAfter
                pendingAfter = []
            }
        case "w:tc":
            if !tables.isEmpty {
                let s = tables[tables.count - 1]
                tables[tables.count - 1].row.append(TableCell(paragraphs: s.cell))
            }
        case "w:tr":
            if !tables.isEmpty { tables[tables.count - 1].rows.append(tables[tables.count - 1].row) }
        case "w:tbl":
            guard let t = tables.popLast() else { break }
            let table = Table(rows: t.rows)
            if tables.isEmpty {
                if stack.isEmpty { blocks.append(.table(table)) } else { pendingAfter.append(.table(table)) }
            } else {
                // Nested table: flatten its text into the outer cell.
                for row in table.rows { for c in row { tables[tables.count - 1].cell += c.paragraphs } }
            }
        default: break
        }
    }

    /// A page break inside a paragraph ends the text before it, emits a
    /// page break, and continues the same paragraph formatting after it.
    private func flushParagraphSplitForPageBreak() {
        guard tables.isEmpty, stack.isEmpty, paragraph != nil else { return }
        if let r = run, !r.text.isEmpty { emit(r); run?.text = "" }
        var p = paragraph!
        p.normalize()
        if !p.runs.isEmpty { blocks.append(.paragraph(p)) }
        blocks.append(.pageBreak)
        var next = Paragraph(runs: [], styleId: p.styleId, alignment: p.alignment,
                             numberingId: p.numberingId, listLevel: p.listLevel)
        next.leftIndentTwips = p.leftIndentTwips
        paragraph = next
        continuesAfterPageBreak = true
    }
}

/// Text of header, footer, footnote and comment parts.
enum PartText {
    struct Result { var text: String?; var watermark: String?; var hasPageField: Bool }
    struct Note { var id: Int; var special: Bool; var author: String; var date: String; var text: String }

    static func parse(_ xml: [UInt8]) -> Result {
        let d = D()
        let p = XMLParser(data: Data(xml))
        p.delegate = d
        _ = p.parse()
        let text = d.paragraphs.filter { !$0.isEmpty }.joined(separator: "\n")
        return Result(text: text.isEmpty ? nil : text, watermark: d.watermark, hasPageField: d.pageField)
    }

    static func parseNotes(_ xml: [UInt8]) -> [Note] {
        let d = D()
        let p = XMLParser(data: Data(xml))
        p.delegate = d
        _ = p.parse()
        return d.notes
    }

    private final class D: NSObject, XMLParserDelegate {
        var paragraphs: [String] = []
        var watermark: String?
        var pageField = false
        var notes: [Note] = []
        private var note: Note?
        private var noteParas: [String] = []
        private var current = ""
        private var inText = false
        private var inInstr = false
        private var instr = ""
        /// Per open field: is it a page-number field, and is its result being read?
        private var fields: [(page: Bool, result: Bool)] = []
        private var skip = 0

        private var hidingResult: Bool { fields.contains { $0.page && $0.result } }

        func parser(_ p: XMLParser, didStartElement n: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String] = [:]) {
            if skip > 0 { skip += 1; return }
            switch n {
            case "mc:Fallback": skip = 1
            case "w:footnote", "w:endnote", "w:comment":
                let special = a["w:type"].map { $0 != "normal" } ?? false
                note = Note(id: a["w:id"].flatMap(Int.init) ?? 0, special: special, author: a["w:author"] ?? "",
                            date: a["w:date"] ?? "", text: "")
                noteParas = []
            case "w:p": current = ""
            case "w:t": inText = true
            case "w:tab": current += "\t"
            case "w:br", "w:cr": current += "\n"
            case "w:instrText": inInstr = true; instr = ""
            case "w:fldSimple":
                let page = Self.isPage(a["w:instr"] ?? "")
                if page { pageField = true }
                fields.append((page, true))
            case "w:fldChar":
                switch a["w:fldCharType"] {
                case "begin": fields.append((false, false))
                case "separate": if !fields.isEmpty { fields[fields.count - 1].result = true }
                case "end": _ = fields.popLast()
                default: break
                }
            case "v:textpath": if let s = a["string"], !s.isEmpty { watermark = s }
            default: break
            }
        }

        static func isPage(_ instr: String) -> Bool {
            let w = instr.trimmingCharacters(in: .whitespaces).uppercased()
            return w.hasPrefix("PAGE") && !w.hasPrefix("PAGEREF")
        }

        func parser(_ p: XMLParser, foundCharacters s: String) {
            if skip > 0 { return }
            if inText && !hidingResult { current += s }
            if inInstr { instr += s }
        }

        func parser(_ p: XMLParser, didEndElement n: String, namespaceURI: String?, qualifiedName: String?) {
            if skip > 0 { skip -= 1; return }
            switch n {
            case "w:t": inText = false
            case "w:instrText":
                inInstr = false
                if Self.isPage(instr), !fields.isEmpty { fields[fields.count - 1].page = true; pageField = true }
            case "w:fldSimple": _ = fields.popLast()
            case "w:p":
                var t = current
                // "Page 3" footers keep only the text before the number.
                if pageField, t.trimmingCharacters(in: .whitespaces).lowercased() == "page" { t = "" }
                if note != nil { noteParas.append(t) } else { paragraphs.append(t) }
            case "w:footnote", "w:endnote", "w:comment":
                if var nt = note {
                    nt.text = noteParas.joined(separator: "\n").trimmingCharacters(in: .whitespaces)
                    notes.append(nt)
                }
                note = nil
            default: break
            }
        }
    }
}

/// Word's bibliography sources (`b:Sources` in customXml/itemN.xml).
enum SourcesParser {
    static func parse(_ xml: [UInt8]) -> [Source]? {
        let s = String(decoding: xml.prefix(2000), as: UTF8.self)
        guard s.contains("Sources") && s.contains("bibliography") else { return nil }
        let d = D()
        let p = XMLParser(data: Data(xml))
        p.delegate = d
        _ = p.parse()
        return d.sources
    }

    private final class D: NSObject, XMLParserDelegate {
        var sources: [Source] = []
        private var fields: [String: String] = [:]
        private var people: [String] = []
        private var last = "", first = ""
        private var buf = ""
        private var inSource = false

        private func local(_ n: String) -> String { String(n.split(separator: ":").last ?? Substring(n)) }

        func parser(_ p: XMLParser, didStartElement n: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String] = [:]) {
            let l = local(n)
            if l == "Source" { inSource = true; fields = [:]; people = [] }
            if l == "Person" { last = ""; first = "" }
            buf = ""
        }
        func parser(_ p: XMLParser, foundCharacters s: String) { buf += s }
        func parser(_ p: XMLParser, didEndElement n: String, namespaceURI: String?, qualifiedName: String?) {
            guard inSource else { return }
            let l = local(n)
            switch l {
            case "Last": last = buf
            case "First": first = buf
            case "Person": people.append(first.isEmpty ? last : "\(last), \(first)")
            case "Corporate": people.append(buf)
            case "Tag", "Title", "Year", "Publisher": fields[l] = buf
            case "Source":
                sources.append(Source(tag: fields["Tag"] ?? "Source\(sources.count + 1)", author: people.joined(separator: "; "),
                                      title: fields["Title"] ?? "", year: fields["Year"] ?? "", publisher: fields["Publisher"] ?? ""))
                inSource = false
            default: break
            }
            buf = ""
        }
    }
}

private enum CorePropsParser {
    final class D: NSObject, XMLParserDelegate {
        var out: [String: String] = [:]
        var current: String?
        var buf = ""
        func parser(_ p: XMLParser, didStartElement n: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
            if n == "dc:title" || n == "dc:creator" { current = String(n.dropFirst(3)); buf = "" }
        }
        func parser(_ p: XMLParser, foundCharacters s: String) { if current != nil { buf += s } }
        func parser(_ p: XMLParser, didEndElement n: String, namespaceURI: String?, qualifiedName: String?) {
            if let c = current, n == "dc:" + c { out[c] = buf; current = nil }
        }
    }
    static func parse(_ data: Data) -> [String: String] {
        let d = D()
        let p = XMLParser(data: data)
        p.delegate = d
        _ = p.parse()
        return d.out
    }
}
