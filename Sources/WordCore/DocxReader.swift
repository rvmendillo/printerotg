import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

public enum DocxError: Error, Equatable {
    case missingMainDocument
    case xml(String)
}

/// A loaded OOXML package. Keeps every original part so saving preserves
/// styles, numbering, media, headers and features this editor does not model.
public struct DocxPackage {
    public var document: WordDocument
    public var originalParts: [String: [UInt8]]
    public var partOrder: [String]
    public var mainPart: String
}

public enum DocxReader {
    public static func read(_ data: Data) throws -> DocxPackage {
        let zip = try ZipArchive(data: data)
        let main = mainDocumentPath(zip) ?? "word/document.xml"
        guard let xml = zip.entries[main] else { throw DocxError.missingMainDocument }
        var doc = try parseDocumentXML(Data(xml))
        if let core = zip.entries["docProps/core.xml"] {
            let props = CorePropsParser.parse(Data(core))
            doc.title = props["title"]
            doc.author = props["creator"]
        }
        return DocxPackage(document: doc, originalParts: zip.entries, partOrder: zip.order, mainPart: main)
    }

    /// Resolves the main part from _rels/.rels so packages that do not use
    /// the default "word/document.xml" name still open.
    static func mainDocumentPath(_ zip: ZipArchive) -> String? {
        guard let rels = zip.string("_rels/.rels") else { return nil }
        let pattern = #"<Relationship[^>]*Type="[^"]*/officeDocument"[^>]*>"#
        guard let r = rels.range(of: pattern, options: .regularExpression) else { return nil }
        let tag = String(rels[r])
        guard let t = tag.range(of: #"Target="([^"]+)""#, options: .regularExpression) else { return nil }
        var target = String(tag[t]).dropFirst(8).dropLast()
        if target.hasPrefix("/") { target = target.dropFirst() }
        return String(target)
    }

    public static func parseDocumentXML(_ data: Data) throws -> WordDocument {
        let delegate = DocumentXMLDelegate()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = false
        parser.delegate = delegate
        guard parser.parse() else {
            throw DocxError.xml(parser.parserError?.localizedDescription ?? "parse failed")
        }
        return WordDocument(blocks: delegate.blocks, page: delegate.page)
    }
}

private func isOn(_ attrs: [String: String]) -> Bool {
    guard let v = attrs["w:val"] else { return true }
    return !(v == "0" || v == "false" || v == "off" || v == "none")
}

/// Streaming parser for word/document.xml. Tracks table nesting so cell
/// paragraphs land in the right cell.
private final class DocumentXMLDelegate: NSObject, XMLParserDelegate {
    var blocks: [Block] = []
    var page = PageSetup()

    private var paragraph: Paragraph?
    private var run: Run?
    private var inRunProps = false
    private var inText = false
    private var text = ""
    /// The current paragraph is the remainder after an inline page break;
    /// if it stays empty it is dropped instead of becoming a blank paragraph.
    private var continuesAfterPageBreak = false

    // Table stack: each level holds rows, current row, current cell paragraphs.
    private struct TableState { var rows: [[TableCell]] = []; var row: [TableCell] = []; var cell: [Paragraph] = [] }
    private var tables: [TableState] = []

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes a: [String: String] = [:]) {
        switch name {
        case "w:tbl": tables.append(TableState())
        case "w:tr": if !tables.isEmpty { tables[tables.count - 1].row = [] }
        case "w:tc": if !tables.isEmpty { tables[tables.count - 1].cell = [] }
        case "w:p": paragraph = Paragraph(); continuesAfterPageBreak = false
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
        case "w:ilvl": paragraph?.listLevel = Int(a["w:val"] ?? "0") ?? 0
        case "w:numId": paragraph?.numberingId = Int(a["w:val"] ?? "")
        case "w:r": run = Run(text: "")
        case "w:rPr": inRunProps = run != nil
        case "w:b" where inRunProps: run?.bold = isOn(a)
        case "w:i" where inRunProps: run?.italic = isOn(a)
        case "w:u" where inRunProps: run?.underline = isOn(a)
        case "w:strike" where inRunProps: run?.strike = isOn(a)
        case "w:sz" where inRunProps: run?.halfPoints = Int(a["w:val"] ?? "")
        case "w:rFonts" where inRunProps: run?.font = a["w:ascii"] ?? a["w:hAnsi"]
        case "w:highlight" where inRunProps:
            if let h = a["w:val"], h != "none" { run?.highlight = h }
        case "w:color" where inRunProps:
            if let c = a["w:val"], c != "auto" { run?.color = c.uppercased() }
        case "w:t": inText = true; text = ""
        case "w:tab": run?.text += "\t"
        case "w:cr": run?.text += "\n"
        case "w:br":
            if a["w:type"] == "page" {
                flushParagraphSplitForPageBreak()
            } else {
                run?.text += "\n"
            }
        case "w:pgSz":
            if let w = a["w:w"].flatMap(Int.init) { page.widthTwips = w }
            if let h = a["w:h"].flatMap(Int.init) { page.heightTwips = h }
            page.landscape = a["w:orient"] == "landscape"
        case "w:pgMar":
            if let m = a["w:left"].flatMap(Int.init) { page.marginTwips = m }
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inText { text += string }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        switch name {
        case "w:t": run?.text += text; inText = false
        case "w:rPr": inRunProps = false
        case "w:r":
            if let r = run { paragraph?.runs.append(r) }
            run = nil
        case "w:p":
            if var p = paragraph {
                p.normalize()
                if continuesAfterPageBreak && p.runs.isEmpty {
                    // Nothing followed the page break in this paragraph.
                } else if tables.isEmpty {
                    blocks.append(.paragraph(p))
                } else {
                    tables[tables.count - 1].cell.append(p)
                }
            }
            paragraph = nil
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
                blocks.append(.table(table))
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
        guard tables.isEmpty, var p = paragraph else { return }
        if let r = run, !r.text.isEmpty { p.runs.append(r); run?.text = "" }
        p.normalize()
        if !p.runs.isEmpty { blocks.append(.paragraph(p)) }
        blocks.append(.pageBreak)
        paragraph = Paragraph(runs: [], styleId: p.styleId, alignment: p.alignment,
                              numberingId: p.numberingId, listLevel: p.listLevel)
        continuesAfterPageBreak = true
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
