import Foundation

public enum DocxWriter {
    static let wNS = "http://schemas.openxmlformats.org/wordprocessingml/2006/main"

    /// Writes a document. With `basedOn`, every original part is kept and only
    /// the main document part (and core title/author) is replaced, so styles,
    /// images, headers, comments and other parts survive a round trip.
    public static func write(_ doc: WordDocument, basedOn package: DocxPackage? = nil) -> Data {
        var zip = ZipWriter()
        let body = documentXML(doc)
        if let pkg = package {
            var written = Set<String>()
            for name in pkg.partOrder {
                if name == pkg.mainPart {
                    zip.add(name, body)
                } else if name == "docProps/core.xml" {
                    zip.add(name, coreXML(doc))
                } else if let bytes = pkg.originalParts[name] {
                    zip.add(name, bytes)
                }
                written.insert(name)
            }
            if !written.contains(pkg.mainPart) { zip.add(pkg.mainPart, body) }
            return zip.finish()
        }
        // [Content_Types].xml must be first for some strict readers.
        zip.add("[Content_Types].xml", contentTypes)
        zip.add("_rels/.rels", rootRels)
        zip.add("docProps/core.xml", coreXML(doc))
        zip.add("docProps/app.xml", appXML)
        zip.add("word/document.xml", body)
        zip.add("word/_rels/document.xml.rels", documentRels)
        zip.add("word/styles.xml", stylesXML)
        zip.add("word/numbering.xml", numberingXML)
        zip.add("word/settings.xml", settingsXML)
        return zip.finish()
    }

    public static func escape(_ s: String) -> String {
        var o = ""
        o.reserveCapacity(s.count)
        for ch in s.unicodeScalars {
            switch ch {
            case "&": o += "&amp;"
            case "<": o += "&lt;"
            case ">": o += "&gt;"
            case "\"": o += "&quot;"
            default:
                // XML 1.0 forbids most C0 control characters.
                if ch.value < 0x20 && ch != "\t" && ch != "\n" && ch != "\r" { continue }
                o.unicodeScalars.append(ch)
            }
        }
        return o
    }

    static func documentXML(_ doc: WordDocument) -> String {
        var x = #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>"# + "\n"
        x += #"<w:document xmlns:w="\#(wNS)" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><w:body>"#
        for block in doc.blocks {
            switch block {
            case .paragraph(let p): x += paragraphXML(p)
            case .pageBreak: x += #"<w:p><w:r><w:br w:type="page"/></w:r></w:p>"#
            case .table(let t): x += tableXML(t)
            }
        }
        let p = doc.page
        let orient = p.landscape ? #" w:orient="landscape""# : ""
        x += #"<w:sectPr><w:pgSz w:w="\#(p.widthTwips)" w:h="\#(p.heightTwips)"\#(orient)/>"#
        x += #"<w:pgMar w:top="\#(p.marginTwips)" w:right="\#(p.marginTwips)" w:bottom="\#(p.marginTwips)" w:left="\#(p.marginTwips)" w:header="720" w:footer="720" w:gutter="0"/></w:sectPr>"#
        x += "</w:body></w:document>"
        return x
    }

    static func paragraphXML(_ p: Paragraph) -> String {
        var x = "<w:p>"
        var ppr = ""
        if let s = p.styleId { ppr += #"<w:pStyle w:val="\#(escape(s))"/>"# }
        if let n = p.numberingId { ppr += #"<w:numPr><w:ilvl w:val="\#(p.listLevel)"/><w:numId w:val="\#(n)"/></w:numPr>"# }
        if let a = p.alignment { ppr += #"<w:jc w:val="\#(a.rawValue)"/>"# }
        if !ppr.isEmpty { x += "<w:pPr>\(ppr)</w:pPr>" }
        for r in p.runs { x += runXML(r) }
        return x + "</w:p>"
    }

    static func runXML(_ r: Run) -> String {
        var rpr = ""
        if let f = r.font { let e = escape(f); rpr += #"<w:rFonts w:ascii="\#(e)" w:hAnsi="\#(e)" w:cs="\#(e)"/>"# }
        if r.bold { rpr += "<w:b/>" }
        if r.italic { rpr += "<w:i/>" }
        if r.strike { rpr += "<w:strike/>" }
        if let c = r.color { rpr += #"<w:color w:val="\#(escape(c))"/>"# }
        if let h = r.highlight { rpr += #"<w:highlight w:val="\#(escape(h))"/>"# }
        if let s = r.halfPoints { rpr += #"<w:sz w:val="\#(s)"/><w:szCs w:val="\#(s)"/>"# }
        if r.underline { rpr += #"<w:u w:val="single"/>"# }
        var x = "<w:r>"
        if !rpr.isEmpty { x += "<w:rPr>\(rpr)</w:rPr>" }
        // Tabs and line breaks are elements in OOXML, not characters.
        var chunk = ""
        func flush() {
            if !chunk.isEmpty { x += #"<w:t xml:space="preserve">\#(escape(chunk))</w:t>"#; chunk = "" }
        }
        for ch in r.text {
            switch ch {
            case "\t": flush(); x += "<w:tab/>"
            case "\n", "\r\n", "\r": flush(); x += "<w:br/>"
            default: chunk.append(ch)
            }
        }
        flush()
        return x + "</w:r>"
    }

    static func tableXML(_ t: Table) -> String {
        let cols = t.rows.map(\.count).max() ?? 0
        var x = #"<w:tbl><w:tblPr><w:tblStyle w:val="TableGrid"/><w:tblW w:w="0" w:type="auto"/></w:tblPr><w:tblGrid>"#
        for _ in 0..<cols { x += #"<w:gridCol w:w="\#(9360 / Swift.max(cols, 1))"/>"# }
        x += "</w:tblGrid>"
        for row in t.rows {
            x += "<w:tr>"
            for cell in row {
                x += #"<w:tc><w:tcPr><w:tcW w:w="0" w:type="auto"/></w:tcPr>"#
                // A cell must contain at least one paragraph.
                let ps = cell.paragraphs.isEmpty ? [Paragraph()] : cell.paragraphs
                for p in ps { x += paragraphXML(p) }
                x += "</w:tc>"
            }
            x += "</w:tr>"
        }
        return x + "</w:tbl>"
    }

    static func coreXML(_ doc: WordDocument) -> String {
        var x = #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?><cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:dcterms="http://purl.org/dc/terms/" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">"#
        if let t = doc.title { x += "<dc:title>\(escape(t))</dc:title>" }
        if let a = doc.author { x += "<dc:creator>\(escape(a))</dc:creator>" }
        return x + "</cp:coreProperties>"
    }

    static let contentTypes = #"""
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Default Extension="png" ContentType="image/png"/><Default Extension="jpeg" ContentType="image/jpeg"/><Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/><Override PartName="/word/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml"/><Override PartName="/word/numbering.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.numbering+xml"/><Override PartName="/word/settings.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.settings+xml"/><Override PartName="/docProps/core.xml" ContentType="application/vnd.openxmlformats-package.core-properties+xml"/><Override PartName="/docProps/app.xml" ContentType="application/vnd.openxmlformats-officedocument.extended-properties+xml"/></Types>
    """#

    static let rootRels = #"""
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties" Target="docProps/core.xml"/><Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/extended-properties" Target="docProps/app.xml"/></Relationships>
    """#

    static let documentRels = #"""
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/numbering" Target="numbering.xml"/><Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/settings" Target="settings.xml"/></Relationships>
    """#

    static let appXML = #"""
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/extended-properties"><Application>PrinterOTG Writer</Application></Properties>
    """#

    /// compatibilityMode 15 = Word 2013+ layout; older Word versions open it fine.
    static let settingsXML = #"""
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <w:settings xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:defaultTabStop w:val="720"/><w:compat><w:compatSetting w:name="compatibilityMode" w:uri="http://schemas.microsoft.com/office/word" w:val="15"/></w:compat></w:settings>
    """#

    static let stylesXML = #"""
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <w:styles xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:docDefaults><w:rPrDefault><w:rPr><w:rFonts w:ascii="Calibri" w:hAnsi="Calibri" w:cs="Calibri"/><w:sz w:val="22"/><w:szCs w:val="22"/></w:rPr></w:rPrDefault><w:pPrDefault><w:pPr><w:spacing w:after="160" w:line="259" w:lineRule="auto"/></w:pPr></w:pPrDefault></w:docDefaults><w:style w:type="paragraph" w:default="1" w:styleId="Normal"><w:name w:val="Normal"/><w:qFormat/></w:style><w:style w:type="paragraph" w:styleId="Title"><w:name w:val="Title"/><w:basedOn w:val="Normal"/><w:qFormat/><w:rPr><w:sz w:val="56"/></w:rPr></w:style><w:style w:type="paragraph" w:styleId="Heading1"><w:name w:val="heading 1"/><w:basedOn w:val="Normal"/><w:next w:val="Normal"/><w:qFormat/><w:pPr><w:keepNext/><w:spacing w:before="240"/><w:outlineLvl w:val="0"/></w:pPr><w:rPr><w:b/><w:sz w:val="32"/></w:rPr></w:style><w:style w:type="paragraph" w:styleId="Heading2"><w:name w:val="heading 2"/><w:basedOn w:val="Normal"/><w:next w:val="Normal"/><w:qFormat/><w:pPr><w:keepNext/><w:spacing w:before="40"/><w:outlineLvl w:val="1"/></w:pPr><w:rPr><w:b/><w:sz w:val="26"/></w:rPr></w:style><w:style w:type="paragraph" w:styleId="ListParagraph"><w:name w:val="List Paragraph"/><w:basedOn w:val="Normal"/><w:pPr><w:ind w:left="720"/></w:pPr></w:style><w:style w:type="table" w:styleId="TableGrid"><w:name w:val="Table Grid"/><w:tblPr><w:tblBorders><w:top w:val="single" w:sz="4" w:space="0" w:color="auto"/><w:left w:val="single" w:sz="4" w:space="0" w:color="auto"/><w:bottom w:val="single" w:sz="4" w:space="0" w:color="auto"/><w:right w:val="single" w:sz="4" w:space="0" w:color="auto"/><w:insideH w:val="single" w:sz="4" w:space="0" w:color="auto"/><w:insideV w:val="single" w:sz="4" w:space="0" w:color="auto"/></w:tblBorders></w:tblPr></w:style></w:styles>
    """#

    /// numId 1 = bullets, numId 2 = decimal numbering.
    static let numberingXML = #"""
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <w:numbering xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:abstractNum w:abstractNumId="0"><w:multiLevelType w:val="hybridMultilevel"/><w:lvl w:ilvl="0"><w:start w:val="1"/><w:numFmt w:val="bullet"/><w:lvlText w:val="•"/><w:lvlJc w:val="left"/><w:pPr><w:ind w:left="720" w:hanging="360"/></w:pPr></w:lvl></w:abstractNum><w:abstractNum w:abstractNumId="1"><w:multiLevelType w:val="hybridMultilevel"/><w:lvl w:ilvl="0"><w:start w:val="1"/><w:numFmt w:val="decimal"/><w:lvlText w:val="%1."/><w:lvlJc w:val="left"/><w:pPr><w:ind w:left="720" w:hanging="360"/></w:pPr></w:lvl></w:abstractNum><w:num w:numId="1"><w:abstractNumId w:val="0"/></w:num><w:num w:numId="2"><w:abstractNumId w:val="1"/></w:num></w:numbering>
    """#
}
