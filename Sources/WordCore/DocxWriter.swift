import Foundation

public enum DocxWriter {
    static let wNS = "http://schemas.openxmlformats.org/wordprocessingml/2006/main"
    static let relNS = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
    static let namespaces = #"xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" xmlns:wp="http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:pic="http://schemas.openxmlformats.org/drawingml/2006/picture" xmlns:m="http://schemas.openxmlformats.org/officeDocument/2006/math" xmlns:v="urn:schemas-microsoft-com:vml" xmlns:o="urn:schemas-microsoft-com:office:office" xmlns:w10="urn:schemas-microsoft-com:office:word""#

    /// Relationship types this writer generates; the same kinds in an
    /// original package are replaced, everything else is kept.
    static let managedKinds: Set<String> = ["image", "hyperlink", "header", "footer", "footnotes", "comments",
                                            "commentsExtended", "commentsIds", "commentsExtensible"]

    /// Writes a document. With `basedOn`, every original part is kept except
    /// those this editor regenerates (main text, headers/footers, footnotes,
    /// comments, pictures), so styles, themes, endnotes and the like survive.
    public static func write(_ doc: WordDocument, basedOn package: DocxPackage? = nil) -> Data {
        let main = package?.mainPart ?? "word/document.xml"
        var out = Output(dir: (main as NSString).deletingLastPathComponent)
        if let pkg = package { out.reserved = Set(Package.rels(pkg.originalParts[Package.relsPath(for: main)]).map(\.id)) }
        let body = documentXML(doc, &out, mainPart: main)
        if let pkg = package { return rewrite(pkg, doc, body, out) }

        var zip = ZipWriter()
        var rels: [Rel] = [
            Rel(id: "rId1", type: relNS + "/styles", target: "styles.xml", external: false),
            Rel(id: "rId2", type: relNS + "/numbering", target: "numbering.xml", external: false),
            Rel(id: "rId3", type: relNS + "/settings", target: "settings.xml", external: false),
        ]
        if !doc.sources.isEmpty { out.rels += bibliographyParts(&out.parts, doc.sources, existing: []) }
        rels += out.rels
        var types = ContentTypes(defaultTypes)
        for p in out.parts { types.add(part: p.path, type: p.contentType) }
        types.add(part: "/word/settings.xml", type: "application/vnd.openxmlformats-officedocument.wordprocessingml.settings+xml")
        // [Content_Types].xml must be first for some strict readers.
        zip.add("[Content_Types].xml", types.xml)
        zip.add("_rels/.rels", rootRels)
        zip.add("docProps/core.xml", coreXML(doc))
        zip.add("docProps/app.xml", appXML)
        zip.add("word/document.xml", body)
        zip.add("word/_rels/document.xml.rels", relsXML(rels))
        zip.add("word/styles.xml", stylesXML)
        zip.add("word/numbering.xml", numberingXML)
        zip.add("word/settings.xml", patchSettings(settingsXML, doc, footnotes: false))
        for p in out.parts { zip.add(p.path.hasPrefix("/") ? String(p.path.dropFirst()) : p.path, p.bytes) }
        return zip.finish()
    }

    // MARK: - Package rewrite

    private static func rewrite(_ pkg: DocxPackage, _ doc: WordDocument, _ body: String, _ out: Output) -> Data {
        let main = pkg.mainPart
        let relsPath = Package.relsPath(for: main)
        let oldRels = Package.rels(pkg.originalParts[relsPath])
        var dropped = Set<String>()
        var replacedMedia = Set<String>()
        var kept: [Rel] = []
        var bibliographyItem: String?
        for r in oldRels {
            let path = Package.resolve(r.target, from: main)
            if r.kind == "customXml", let bytes = pkg.originalParts[path], SourcesParser.parse(bytes) != nil {
                bibliographyItem = path
            }
            if managedKinds.contains(r.kind) {
                if r.kind == "image" && !r.external { replacedMedia.insert(path) }
                if !r.external && r.kind != "image" {
                    dropped.insert(path)
                    dropped.insert(Package.relsPath(for: path))
                }
            } else {
                kept.append(r)
            }
        }
        var newRels = kept + out.rels
        var extraParts = out.parts
        // Bibliography sources.
        if !doc.sources.isEmpty || bibliographyItem != nil {
            let xml = sourcesXML(doc.sources)
            if let item = bibliographyItem {
                extraParts.append(Part(path: item, bytes: Array(xml.utf8), contentType: nil))
                dropped.insert(item)
            } else {
                newRels.append(contentsOf: bibliographyParts(&extraParts, doc.sources, existing: Set(pkg.partOrder)))
            }
        }
        // Settings: switch tracking/hyphenation, drop footnote separators that
        // the regenerated footnotes part replaces.
        var settingsPath: String?
        if let s = kept.first(where: { $0.kind == "settings" }) { settingsPath = Package.resolve(s.target, from: main) }
        let needsSettings = doc.trackChanges || doc.hyphenation
        if settingsPath == nil && needsSettings {
            let path = Package.resolve("settings.xml", from: main)
            settingsPath = path
            var id = 1
            while newRels.contains(where: { $0.id == "rIdS\(id)" }) { id += 1 }
            newRels.append(Rel(id: "rIdS\(id)", type: relNS + "/settings", target: "settings.xml", external: false))
            extraParts.append(Part(path: path, bytes: Array(patchSettings(settingsXML, doc, footnotes: false).utf8),
                                   contentType: "application/vnd.openxmlformats-officedocument.wordprocessingml.settings+xml"))
        }

        // Every part referenced from a kept .rels file, to keep shared media.
        var referenced = Set<String>()
        var outputs: [(String, [UInt8])] = []
        for name in pkg.partOrder where !dropped.contains(name) {
            guard var bytes = pkg.originalParts[name] else { continue }
            if name == main {
                bytes = Array(body.utf8)
            } else if name == relsPath {
                bytes = Array(relsXML(newRels).utf8)
            } else if name == "docProps/core.xml" {
                bytes = Array(coreXML(doc).utf8)
            } else if name == settingsPath, extraParts.allSatisfy({ $0.path != name }) {
                bytes = Array(patchSettings(String(decoding: bytes, as: UTF8.self), doc, footnotes: true).utf8)
            }
            outputs.append((name, bytes))
        }
        if !pkg.partOrder.contains(relsPath) && !newRels.isEmpty { outputs.append((relsPath, Array(relsXML(newRels).utf8))) }
        for p in extraParts {
            let path = p.path.hasPrefix("/") ? String(p.path.dropFirst()) : p.path
            if let i = outputs.firstIndex(where: { $0.0 == path }) { outputs[i].1 = p.bytes } else { outputs.append((path, p.bytes)) }
        }
        for (name, bytes) in outputs where name.hasSuffix(".rels") {
            let owner = ownerPart(ofRels: name)
            for r in Package.rels(bytes) where !r.external { referenced.insert(Package.resolve(r.target, from: owner)) }
        }
        // Pictures this writer replaced that nothing points at any more.
        outputs.removeAll { name, _ in replacedMedia.contains(name) && !referenced.contains(name) }
        let names = Set(outputs.map(\.0))
        var types = ContentTypes(String(decoding: pkg.originalParts["[Content_Types].xml"] ?? Array(defaultTypes.utf8), as: UTF8.self))
        types.removeOverrides { !names.contains($0) }
        for p in extraParts { types.add(part: p.path, type: p.contentType) }
        var zip = ZipWriter()
        zip.add("[Content_Types].xml", types.xml)
        for (name, bytes) in outputs where name != "[Content_Types].xml" { zip.add(name, bytes) }
        return zip.finish()
    }

    /// "word/_rels/document.xml.rels" -> "word/document.xml".
    static func ownerPart(ofRels rels: String) -> String {
        let dir = ((rels as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
        let file = String((rels as NSString).lastPathComponent.dropLast(5))
        return dir.isEmpty ? file : "\(dir)/\(file)"
    }

    // MARK: - Output collection

    struct Part { var path: String; var bytes: [UInt8]; var contentType: String? }

    struct Output {
        /// Folder of the main part, e.g. "word".
        var dir: String
        var rels: [Rel] = []
        var parts: [Part] = []
        var reserved = Set<String>()
        var nextRel = 1
        var nextDocPr = 1
        var nextRevision = 1
        var wroteFootnotes = false

        func path(_ file: String) -> String { dir.isEmpty ? "/\(file)" : "/\(dir)/\(file)" }

        mutating func addRel(_ kind: String, _ target: String, external: Bool = false) -> String {
            var id = "rIdW\(nextRel)"
            while reserved.contains(id) { nextRel += 1; id = "rIdW\(nextRel)" }
            nextRel += 1
            rels.append(Rel(id: id, type: DocxWriter.relNS + "/" + kind, target: target, external: external))
            return id
        }
    }

    // MARK: - Document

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
                if ch.value == 0xFFFE || ch.value == 0xFFFF { continue }
                o.unicodeScalars.append(ch)
            }
        }
        return o
    }

    /// Writer state across paragraphs: open comment ranges and fields.
    struct BodyState {
        var commentLeft: [Int: Int] = [:]
        var fieldLeft: [Int: Int] = [:]
        var openFields = Set<Int>()
        var openComments = Set<Int>()
        var footnoteMap: [Int: Int] = [:]
        var comments: [Int] = []
    }

    static func documentXML(_ doc: WordDocument, _ out: inout Output, mainPart: String = "word/document.xml") -> String {
        var state = BodyState()
        for p in doc.allParagraphs {
            for r in p.runs {
                if let c = r.commentId { state.commentLeft[c, default: 0] += 1 }
                if let f = r.field { state.fieldLeft[f.id, default: 0] += 1 }
                if let n = r.note, !n.endnote, state.footnoteMap[n.id] == nil { state.footnoteMap[n.id] = state.footnoteMap.count + 1 }
            }
        }
        var x = #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>"# + "\n"
        x += "<w:document \(namespaces)><w:body>"
        for block in doc.blocks {
            switch block {
            case .paragraph(let p): x += paragraphXML(p, &out, &state)
            case .pageBreak: x += #"<w:p><w:r><w:br w:type="page"/></w:r></w:p>"#
            case .table(let t): x += tableXML(t, &out, &state)
            }
        }
        x += sectionXML(doc, &out, &state)
        x += "</w:body></w:document>"
        return x
    }

    private static func sectionXML(_ doc: WordDocument, _ out: inout Output, _ state: inout BodyState) -> String {
        var x = "<w:sectPr>"
        if doc.header != nil || doc.watermark != nil {
            let n = out.parts.count + 1
            let file = "header\(n)W.xml"
            out.parts.append(Part(path: out.path(file), bytes: Array(headerXML(doc).utf8),
                                  contentType: "application/vnd.openxmlformats-officedocument.wordprocessingml.header+xml"))
            x += #"<w:headerReference w:type="default" r:id="\#(out.addRel("header", file))"/>"#
        }
        if doc.footer != nil || doc.pageNumbers {
            let n = out.parts.count + 1
            let file = "footer\(n)W.xml"
            out.parts.append(Part(path: out.path(file), bytes: Array(footerXML(doc).utf8),
                                  contentType: "application/vnd.openxmlformats-officedocument.wordprocessingml.footer+xml"))
            x += #"<w:footerReference w:type="default" r:id="\#(out.addRel("footer", file))"/>"#
        }
        if !state.footnoteMap.isEmpty {
            out.parts.append(Part(path: out.path("footnotes.xml"), bytes: Array(footnotesXML(doc, state.footnoteMap).utf8),
                                  contentType: "application/vnd.openxmlformats-officedocument.wordprocessingml.footnotes+xml"))
            _ = out.addRel("footnotes", "footnotes.xml")
            out.wroteFootnotes = true
        }
        let used = Set(state.comments)
        let comments = doc.comments.filter { used.contains($0.id) }
        if !comments.isEmpty {
            out.parts.append(Part(path: out.path("comments.xml"), bytes: Array(commentsXML(comments).utf8),
                                  contentType: "application/vnd.openxmlformats-officedocument.wordprocessingml.comments+xml"))
            _ = out.addRel("comments", "comments.xml")
        }
        let p = doc.page
        let (w, h) = p.landscape ? (max(p.widthTwips, p.heightTwips), min(p.widthTwips, p.heightTwips))
                                 : (min(p.widthTwips, p.heightTwips), max(p.widthTwips, p.heightTwips))
        let orient = p.landscape ? #" w:orient="landscape""# : ""
        x += #"<w:pgSz w:w="\#(w)" w:h="\#(h)"\#(orient)/>"#
        x += #"<w:pgMar w:top="\#(p.marginTop)" w:right="\#(p.marginRight)" w:bottom="\#(p.marginBottom)" w:left="\#(p.marginLeft)" w:header="720" w:footer="720" w:gutter="0"/>"#
        if p.pageBorders {
            x += #"<w:pgBorders w:offsetFrom="page">"#
            for side in ["top", "left", "bottom", "right"] { x += #"<w:\#(side) w:val="single" w:sz="12" w:space="24" w:color="auto"/>"# }
            x += "</w:pgBorders>"
        }
        if p.lineNumbers { x += #"<w:lnNumType w:countBy="1" w:restart="continuous"/>"# }
        if p.columns > 1 { x += #"<w:cols w:num="\#(p.columns)" w:space="720"/>"# }
        return x + "</w:sectPr>"
    }

    private static func plainParagraphs(_ text: String, style: String? = nil, center: Bool = false) -> String {
        text.components(separatedBy: "\n").map { line in
            var ppr = ""
            if let s = style { ppr += #"<w:pStyle w:val="\#(s)"/>"# }
            if center { ppr += #"<w:jc w:val="center"/>"# }
            return "<w:p>" + (ppr.isEmpty ? "" : "<w:pPr>\(ppr)</w:pPr>") + runXMLText(line, rpr: "", deleted: false) + "</w:p>"
        }.joined()
    }

    static func headerXML(_ doc: WordDocument) -> String {
        var x = #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?><w:hdr \#(namespaces)>"#
        var paras = doc.header.map { plainParagraphs($0, style: "Header") } ?? ""
        if let wm = doc.watermark {
            paras += #"<w:p><w:pPr><w:pStyle w:val="Header"/></w:pPr><w:r><w:pict>"# + watermarkShapeType +
                ##"<v:shape id="PowerPlusWaterMarkObject1" o:spid="_x0000_s2049" type="#_x0000_t136" style="position:absolute;margin-left:0;margin-top:0;width:412.4pt;height:137.45pt;rotation:315;z-index:-251657216;mso-position-horizontal:center;mso-position-horizontal-relative:margin;mso-position-vertical:center;mso-position-vertical-relative:margin" o:allowincell="f" fillcolor="silver" stroked="f"><v:fill opacity=".5"/><v:textpath style="font-family:&quot;Calibri&quot;;font-size:1pt" string="\##(escape(wm))"/><w10:wrap anchorx="margin" anchory="margin"/></v:shape></w:pict></w:r></w:p>"##
        }
        if paras.isEmpty { paras = "<w:p/>" }
        return x + paras + "</w:hdr>"
    }

    static func footerXML(_ doc: WordDocument) -> String {
        var x = #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?><w:ftr \#(namespaces)>"#
        if let f = doc.footer { x += plainParagraphs(f, style: "Footer") }
        if doc.pageNumbers {
            x += #"<w:p><w:pPr><w:pStyle w:val="Footer"/><w:jc w:val="center"/></w:pPr><w:r><w:t xml:space="preserve">Page </w:t></w:r><w:fldSimple w:instr=" PAGE "><w:r><w:t>1</w:t></w:r></w:fldSimple></w:p>"#
        }
        if doc.footer == nil && !doc.pageNumbers { x += "<w:p/>" }
        return x + "</w:ftr>"
    }

    static func footnotesXML(_ doc: WordDocument, _ map: [Int: Int]) -> String {
        var x = #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?><w:footnotes \#(namespaces)>"#
        x += #"<w:footnote w:type="separator" w:id="-1"><w:p><w:pPr><w:spacing w:after="0" w:line="240" w:lineRule="auto"/></w:pPr><w:r><w:separator/></w:r></w:p></w:footnote>"#
        x += #"<w:footnote w:type="continuationSeparator" w:id="0"><w:p><w:pPr><w:spacing w:after="0" w:line="240" w:lineRule="auto"/></w:pPr><w:r><w:continuationSeparator/></w:r></w:p></w:footnote>"#
        for (old, new) in map.sorted(by: { $0.value < $1.value }) {
            let text = doc.footnotes.first { $0.id == old }?.text ?? ""
            x += #"<w:footnote w:id="\#(new)"><w:p><w:pPr><w:pStyle w:val="FootnoteText"/></w:pPr><w:r><w:rPr><w:vertAlign w:val="superscript"/></w:rPr><w:footnoteRef/></w:r>"#
            x += runXMLText(" " + text, rpr: "", deleted: false) + "</w:p></w:footnote>"
        }
        return x + "</w:footnotes>"
    }

    static func commentsXML(_ comments: [Comment]) -> String {
        var x = #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?><w:comments \#(namespaces)>"#
        for c in comments {
            let initials = c.author.split(separator: " ").compactMap(\.first).map(String.init).joined()
            x += #"<w:comment w:id="\#(c.id)" w:author="\#(escape(c.author))" w:date="\#(escape(c.date))" w:initials="\#(escape(initials))">"#
            x += plainParagraphs(c.text, style: "CommentText") + "</w:comment>"
        }
        return x + "</w:comments>"
    }

    static func paragraphXML(_ p: Paragraph, _ out: inout Output, _ state: inout BodyState) -> String {
        var x = "<w:p>"
        var ppr = ""
        if let s = p.styleId { ppr += #"<w:pStyle w:val="\#(escape(s))"/>"# }
        if let n = p.numberingId { ppr += #"<w:numPr><w:ilvl w:val="\#(p.listLevel)"/><w:numId w:val="\#(n)"/></w:numPr>"# }
        if let i = p.leftIndentTwips { ppr += #"<w:ind w:left="\#(i)"/>"# }
        if let a = p.alignment { ppr += #"<w:jc w:val="\#(a.rawValue)"/>"# }
        if !ppr.isEmpty { x += "<w:pPr>\(ppr)</w:pPr>" }

        var openLink: String?
        var openRevision: Revision?
        func close() {
            if let r = openRevision { x += r.kind == .insert ? "</w:ins>" : "</w:del>"; openRevision = nil }
            if openLink != nil { x += "</w:hyperlink>"; openLink = nil }
        }
        for r in p.runs {
            if let c = r.commentId, !state.openComments.contains(c) {
                close()
                x += #"<w:commentRangeStart w:id="\#(c)"/>"#
                state.openComments.insert(c)
                state.comments.append(c)
            }
            if let f = r.field, !state.openFields.contains(f.id) {
                close()
                x += #"<w:r><w:fldChar w:fldCharType="begin"/></w:r><w:r><w:instrText xml:space="preserve">\#(escape(f.instruction))</w:instrText></w:r><w:r><w:fldChar w:fldCharType="separate"/></w:r>"#
                state.openFields.insert(f.id)
            }
            if let m = r.mathXML {
                close()
                x += mathXML(m, r.text)
            } else {
                if openLink != r.link || openRevision != r.revision { close() }
                if openLink == nil, let link = r.link {
                    if link.hasPrefix("#") {
                        x += #"<w:hyperlink w:anchor="\#(escape(String(link.dropFirst())))">"#
                    } else {
                        x += #"<w:hyperlink r:id="\#(out.addRel("hyperlink", link, external: true))" w:history="1">"#
                    }
                    openLink = link
                }
                if openRevision == nil, let rev = r.revision {
                    let tag = rev.kind == .insert ? "w:ins" : "w:del"
                    var date = ""
                    if !rev.date.isEmpty { date = #" w:date="\#(escape(rev.date))""# }
                    x += #"<\#(tag) w:id="\#(out.nextRevision)" w:author="\#(escape(rev.author))"\#(date)>"#
                    out.nextRevision += 1
                    openRevision = rev
                }
                x += runXML(r, &out, state)
            }
            if let f = r.field {
                state.fieldLeft[f.id, default: 1] -= 1
                if state.fieldLeft[f.id] == 0 {
                    close()
                    x += #"<w:r><w:fldChar w:fldCharType="end"/></w:r>"#
                }
            }
            if let c = r.commentId {
                state.commentLeft[c, default: 1] -= 1
                if state.commentLeft[c] == 0 {
                    close()
                    x += #"<w:commentRangeEnd w:id="\#(c)"/><w:r><w:commentReference w:id="\#(c)"/></w:r>"#
                }
            }
        }
        close()
        return x + "</w:p>"
    }

    /// Writes original Office Math unchanged while its text is unchanged.
    static func mathXML(_ original: String, _ text: String) -> String {
        if !original.isEmpty, mathText(original) == text { return original }
        return "<m:oMath><m:r><m:t>\(escape(text))</m:t></m:r></m:oMath>"
    }

    static func mathText(_ xml: String) -> String {
        var out = ""
        var rest = Substring(xml)
        while let r = rest.range(of: #"<m:t(\s[^>]*)?>[^<]*"#, options: .regularExpression) {
            let m = rest[r]
            if let gt = m.firstIndex(of: ">") { out += XMLText.unescape(String(m[m.index(after: gt)...])) }
            rest = rest[r.upperBound...]
        }
        return out
    }

    private static func runProperties(_ r: Run) -> String {
        var rpr = ""
        if let f = r.font { let e = escape(f); rpr += #"<w:rFonts w:ascii="\#(e)" w:hAnsi="\#(e)" w:cs="\#(e)"/>"# }
        if r.bold { rpr += "<w:b/>" }
        if r.italic { rpr += "<w:i/>" }
        if r.strike { rpr += "<w:strike/>" }
        if let c = r.color { rpr += #"<w:color w:val="\#(escape(c))"/>"# }
        if let s = r.halfPoints { rpr += #"<w:sz w:val="\#(s)"/><w:szCs w:val="\#(s)"/>"# }
        if let h = r.highlight { rpr += #"<w:highlight w:val="\#(escape(h))"/>"# }
        if r.underline { rpr += #"<w:u w:val="single"/>"# }
        if let v = r.verticalAlign { rpr += #"<w:vertAlign w:val="\#(escape(v))"/>"# }
        return rpr
    }

    private static func runXML(_ r: Run, _ out: inout Output, _ state: BodyState) -> String {
        let rpr = runProperties(r)
        if let n = r.note {
            let id = n.endnote ? n.id : (state.footnoteMap[n.id] ?? n.id)
            let tag = n.endnote ? "w:endnoteReference" : "w:footnoteReference"
            var props = rpr
            if r.verticalAlign == nil { props += #"<w:vertAlign w:val="superscript"/>"# }
            return #"<w:r><w:rPr>\#(props)</w:rPr><\#(tag) w:id="\#(id)"/></w:r>"#
        }
        if let img = r.image { return imageXML(img, rpr: rpr, &out) }
        return runXMLText(r.text, rpr: rpr, deleted: r.revision?.kind == .delete)
    }

    static func runXMLText(_ text: String, rpr: String, deleted: Bool) -> String {
        var x = "<w:r>"
        if !rpr.isEmpty { x += "<w:rPr>\(rpr)</w:rPr>" }
        let tag = deleted ? "w:delText" : "w:t"
        // Tabs and line breaks are elements in OOXML, not characters.
        var chunk = ""
        func flush() {
            if !chunk.isEmpty { x += #"<\#(tag) xml:space="preserve">\#(escape(chunk))</\#(tag)>"#; chunk = "" }
        }
        for ch in text {
            switch ch {
            case "\t": flush(); x += "<w:tab/>"
            case "\n", "\r\n", "\r": flush(); x += "<w:br/>"
            case "\u{FFFC}": flush()
            default: chunk.append(ch)
            }
        }
        flush()
        return x + "</w:r>"
    }

    static let imageTypes = ["png": "image/png", "jpeg": "image/jpeg", "jpg": "image/jpeg", "gif": "image/gif",
                             "bmp": "image/bmp", "tif": "image/tiff", "tiff": "image/tiff", "emf": "image/x-emf",
                             "wmf": "image/x-wmf", "svg": "image/svg+xml", "webp": "image/webp"]

    private static func imageXML(_ img: InlineImage, rpr: String, _ out: inout Output) -> String {
        let n = out.parts.count + 1
        let ext = imageTypes[img.ext] != nil ? img.ext : "png"
        let file = "media/wimage\(n).\(ext)"
        out.parts.append(Part(path: out.path(file), bytes: [UInt8](img.data), contentType: nil))
        let rel = out.addRel("image", file)
        var cx = img.widthEMU, cy = img.heightEMU
        if cx <= 0 || cy <= 0 {
            let px = ImageSize.pixels(img.data) ?? (96, 96)
            cx = px.0 * 9525; cy = px.1 * 9525
        }
        let id = out.nextDocPr
        out.nextDocPr += 1
        var x = "<w:r>"
        if !rpr.isEmpty { x += "<w:rPr>\(rpr)</w:rPr>" }
        x += #"<w:drawing><wp:inline distT="0" distB="0" distL="0" distR="0"><wp:extent cx="\#(cx)" cy="\#(cy)"/><wp:docPr id="\#(id)" name="Picture \#(id)"/><wp:cNvGraphicFramePr><a:graphicFrameLocks noChangeAspect="1"/></wp:cNvGraphicFramePr><a:graphic><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/picture"><pic:pic><pic:nvPicPr><pic:cNvPr id="\#(id)" name="image\#(id).\#(ext)"/><pic:cNvPicPr/></pic:nvPicPr><pic:blipFill><a:blip r:embed="\#(rel)"/><a:stretch><a:fillRect/></a:stretch></pic:blipFill><pic:spPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="\#(cx)" cy="\#(cy)"/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom></pic:spPr></pic:pic></a:graphicData></a:graphic></wp:inline></w:drawing>"#
        return x + "</w:r>"
    }

    private static func tableXML(_ t: Table, _ out: inout Output, _ state: inout BodyState) -> String {
        let cols = t.rows.map(\.count).max() ?? 0
        let widths = t.columnWidths ?? Array(repeating: 9360 / Swift.max(cols, 1), count: cols)
        var x = "<w:tbl><w:tblPr>"
        if t.borders { x += #"<w:tblStyle w:val="TableGrid"/>"# }
        x += #"<w:tblW w:w="0" w:type="auto"/><w:tblBorders>"#
        for side in ["top", "left", "bottom", "right", "insideH", "insideV"] {
            x += t.borders ? #"<w:\#(side) w:val="single" w:sz="4" w:space="0" w:color="auto"/>"# : #"<w:\#(side) w:val="nil"/>"#
        }
        x += "</w:tblBorders>"
        if t.columnWidths != nil { x += #"<w:tblLayout w:type="fixed"/>"# }
        x += "</w:tblPr><w:tblGrid>"
        for i in 0..<cols { x += #"<w:gridCol w:w="\#(i < widths.count ? widths[i] : widths.last ?? 2000)"/>"# }
        x += "</w:tblGrid>"
        for row in t.rows {
            x += "<w:tr>"
            if let h = t.rowHeight { x += #"<w:trPr><w:trHeight w:val="\#(h)" w:hRule="exact"/></w:trPr>"# }
            for (i, cell) in row.enumerated() {
                if t.columnWidths != nil {
                    x += #"<w:tc><w:tcPr><w:tcW w:w="\#(i < widths.count ? widths[i] : 2000)" w:type="dxa"/></w:tcPr>"#
                } else {
                    x += #"<w:tc><w:tcPr><w:tcW w:w="0" w:type="auto"/></w:tcPr>"#
                }
                // A cell must contain at least one paragraph.
                let ps = cell.paragraphs.isEmpty ? [Paragraph()] : cell.paragraphs
                for p in ps { x += paragraphXML(p, &out, &state) }
                x += "</w:tc>"
            }
            x += "</w:tr>"
        }
        return x + "</w:tbl>"
    }

    // MARK: - Other parts

    static func coreXML(_ doc: WordDocument) -> String {
        var x = #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?><cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:dcterms="http://purl.org/dc/terms/" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">"#
        if let t = doc.title { x += "<dc:title>\(escape(t))</dc:title>" }
        if let a = doc.author { x += "<dc:creator>\(escape(a))</dc:creator>" }
        return x + "</cp:coreProperties>"
    }

    static func relsXML(_ rels: [Rel]) -> String {
        var x = #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">"#
        for r in rels {
            x += #"<Relationship Id="\#(escape(r.id))" Type="\#(escape(r.type))" Target="\#(escape(r.target))"\#(r.external ? #" TargetMode="External""# : "")/>"#
        }
        return x + "</Relationships>"
    }

    static func sourcesXML(_ sources: [Source]) -> String {
        var x = #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?><b:Sources SelectedStyle="\APASixthEditionOfficeOnline.xsl" StyleName="APA" Version="6" xmlns:b="http://schemas.openxmlformats.org/officeDocument/2006/bibliography" xmlns="http://schemas.openxmlformats.org/officeDocument/2006/bibliography">"#
        for s in sources {
            x += "<b:Source><b:Tag>\(escape(s.tag))</b:Tag><b:SourceType>Book</b:SourceType><b:Author><b:Author><b:NameList>"
            for person in s.author.components(separatedBy: ";") {
                let parts = person.split(separator: ",", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                guard let last = parts.first, !last.isEmpty else { continue }
                x += "<b:Person><b:Last>\(escape(last))</b:Last>"
                if parts.count > 1 { x += "<b:First>\(escape(parts[1]))</b:First>" }
                x += "</b:Person>"
            }
            x += "</b:NameList></b:Author></b:Author><b:Title>\(escape(s.title))</b:Title><b:Year>\(escape(s.year))</b:Year>"
            if !s.publisher.isEmpty { x += "<b:Publisher>\(escape(s.publisher))</b:Publisher>" }
            x += "</b:Source>"
        }
        return x + "</b:Sources>"
    }

    /// Adds customXml/itemN.xml with its properties part; returns the document relationship.
    private static func bibliographyParts(_ parts: inout [Part], _ sources: [Source], existing: Set<String>) -> [Rel] {
        var n = 1
        while existing.contains("customXml/item\(n).xml") { n += 1 }
        parts.append(Part(path: "customXml/item\(n).xml", bytes: Array(sourcesXML(sources).utf8), contentType: nil))
        let props = #"<?xml version="1.0" encoding="UTF-8" standalone="no"?><ds:datastoreItem ds:itemID="{6B1F9C1E-0D7A-4C5B-9E51-2A0F5D3C8B\#(String(format: "%02d", n % 100))}" xmlns:ds="http://schemas.openxmlformats.org/officeDocument/2006/customXml"><ds:schemaRefs><ds:schemaRef ds:uri="http://schemas.openxmlformats.org/officeDocument/2006/bibliography"/></ds:schemaRefs></ds:datastoreItem>"#
        parts.append(Part(path: "customXml/itemProps\(n).xml", bytes: Array(props.utf8),
                          contentType: "application/vnd.openxmlformats-officedocument.customXmlProperties+xml"))
        parts.append(Part(path: "customXml/_rels/item\(n).xml.rels",
                          bytes: Array(relsXML([Rel(id: "rId1", type: relNS + "/customXmlProps", target: "itemProps\(n).xml", external: false)]).utf8),
                          contentType: nil))
        return [Rel(id: "rIdWB\(n)", type: relNS + "/customXml", target: "../customXml/item\(n).xml", external: false)]
    }

    // MARK: - Settings

    /// CT_Settings is an ordered sequence; new elements go before the first
    /// element that must follow them.
    static let settingsOrder = ["writeProtection", "view", "zoom", "removePersonalInformation", "removeDateAndTime",
        "doNotDisplayPageBoundaries", "displayBackgroundShape", "printPostScriptOverText", "printFractionalCharacterWidth",
        "printFormsData", "embedTrueTypeFonts", "embedSystemFonts", "saveSubsetFonts", "saveFormsData", "mirrorMargins",
        "alignBordersAndEdges", "bordersDoNotSurroundHeader", "bordersDoNotSurroundFooter", "gutterAtTop",
        "hideSpellingErrors", "hideGrammaticalErrors", "activeWritingStyle", "proofState", "formsDesign",
        "attachedTemplate", "linkStyles", "stylePaneFormatFilter", "stylePaneSortMethod", "documentType", "mailMerge",
        "revisionView", "trackRevisions", "doNotTrackMoves", "doNotTrackFormatting", "documentProtection",
        "autoFormatOverride", "styleLockTheme", "styleLockQFSet", "defaultTabStop", "autoHyphenation",
        "consecutiveHyphenLimit", "hyphenationZone", "doNotHyphenateCaps", "showEnvelope", "summaryLength",
        "clickAndTypeStyle", "defaultTableStyle", "evenAndOddHeaders", "bookFoldRevPrinting", "bookFoldPrinting",
        "bookFoldPrintingSheets", "drawingGridHorizontalSpacing", "drawingGridVerticalSpacing",
        "displayHorizontalDrawingGridEvery", "displayVerticalDrawingGridEvery", "doNotUseMarginsForDrawingGridOrigin",
        "drawingGridHorizontalOrigin", "drawingGridVerticalOrigin", "doNotShadeFormData", "noPunctuationKerning",
        "characterSpacingControl", "printTwoOnOne", "strictFirstAndLastChars", "noLineBreaksAfter", "noLineBreaksBefore",
        "savePreviewPicture", "doNotValidateAgainstSchema", "saveInvalidXml", "ignoreMixedContent",
        "alwaysShowPlaceholderText", "doNotDemarcateInvalidXml", "saveXmlDataOnly", "useXSLTWhenSaving", "saveThroughXslt",
        "showXMLTags", "alwaysMergeEmptyNamespace", "updateFields", "hdrShapeDefaults", "footnotePr", "endnotePr",
        "compat", "docVars", "rsids", "mathPr", "attachedSchema", "themeFontLang", "clrSchemeMapping",
        "doNotIncludeSubdocsInStats", "doNotAutoCompressPictures", "forceUpgrade", "captions", "readModeInkLockDown",
        "smartTagType", "schemaLibrary", "shapeDefaults", "doNotEmbedSmartTags", "decimalSymbol", "listSeparator"]

    static func removeElement(_ name: String, from xml: String) -> String {
        var s = xml
        // <w:name …/> or <w:name …>…</w:name>
        s = s.replacingOccurrences(of: #"<w:\#(name)(\s[^>]*)?/>"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"<w:\#(name)(\s[^>]*)?>.*?</w:\#(name)>"#, with: "", options: .regularExpression)
        return s
    }

    static func insertElement(_ element: String, named name: String, into xml: String) -> String {
        guard let idx = settingsOrder.firstIndex(of: name) else { return xml }
        for follower in settingsOrder[(idx + 1)...] {
            if let r = xml.range(of: #"<w:\#(follower)[\s/>]"#, options: .regularExpression) {
                var s = xml
                s.insert(contentsOf: element, at: r.lowerBound)
                return s
            }
        }
        guard let end = xml.range(of: "</w:settings>") else { return xml }
        var s = xml
        s.insert(contentsOf: element, at: end.lowerBound)
        return s
    }

    static func patchSettings(_ xml: String, _ doc: WordDocument, footnotes: Bool) -> String {
        var s = removeElement("trackRevisions", from: xml)
        s = removeElement("autoHyphenation", from: s)
        if footnotes { s = removeElement("footnotePr", from: s) }
        if doc.trackChanges { s = insertElement("<w:trackRevisions/>", named: "trackRevisions", into: s) }
        if doc.hyphenation { s = insertElement("<w:autoHyphenation/>", named: "autoHyphenation", into: s) }
        return s
    }

    // MARK: - Constant parts

    static let defaultTypes = #"""
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Default Extension="png" ContentType="image/png"/><Default Extension="jpeg" ContentType="image/jpeg"/><Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/><Override PartName="/word/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml"/><Override PartName="/word/numbering.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.numbering+xml"/><Override PartName="/docProps/core.xml" ContentType="application/vnd.openxmlformats-package.core-properties+xml"/><Override PartName="/docProps/app.xml" ContentType="application/vnd.openxmlformats-officedocument.extended-properties+xml"/></Types>
    """#

    static let rootRels = #"""
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties" Target="docProps/core.xml"/><Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/extended-properties" Target="docProps/app.xml"/></Relationships>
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
    <w:styles xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:docDefaults><w:rPrDefault><w:rPr><w:rFonts w:ascii="Calibri" w:hAnsi="Calibri" w:cs="Calibri"/><w:sz w:val="22"/><w:szCs w:val="22"/></w:rPr></w:rPrDefault><w:pPrDefault><w:pPr><w:spacing w:after="160" w:line="259" w:lineRule="auto"/></w:pPr></w:pPrDefault></w:docDefaults><w:style w:type="paragraph" w:default="1" w:styleId="Normal"><w:name w:val="Normal"/><w:qFormat/></w:style><w:style w:type="paragraph" w:styleId="Title"><w:name w:val="Title"/><w:basedOn w:val="Normal"/><w:qFormat/><w:rPr><w:sz w:val="56"/></w:rPr></w:style><w:style w:type="paragraph" w:styleId="Heading1"><w:name w:val="heading 1"/><w:basedOn w:val="Normal"/><w:next w:val="Normal"/><w:qFormat/><w:pPr><w:keepNext/><w:spacing w:before="240"/><w:outlineLvl w:val="0"/></w:pPr><w:rPr><w:b/><w:sz w:val="32"/></w:rPr></w:style><w:style w:type="paragraph" w:styleId="Heading2"><w:name w:val="heading 2"/><w:basedOn w:val="Normal"/><w:next w:val="Normal"/><w:qFormat/><w:pPr><w:keepNext/><w:spacing w:before="40"/><w:outlineLvl w:val="1"/></w:pPr><w:rPr><w:b/><w:sz w:val="26"/></w:rPr></w:style><w:style w:type="paragraph" w:styleId="ListParagraph"><w:name w:val="List Paragraph"/><w:basedOn w:val="Normal"/><w:pPr><w:ind w:left="720"/></w:pPr></w:style><w:style w:type="paragraph" w:styleId="Caption"><w:name w:val="caption"/><w:basedOn w:val="Normal"/><w:next w:val="Normal"/><w:qFormat/><w:pPr><w:spacing w:after="200" w:line="240" w:lineRule="auto"/></w:pPr><w:rPr><w:i/><w:color w:val="44546A"/><w:sz w:val="18"/></w:rPr></w:style><w:style w:type="paragraph" w:styleId="Header"><w:name w:val="header"/><w:basedOn w:val="Normal"/></w:style><w:style w:type="paragraph" w:styleId="Footer"><w:name w:val="footer"/><w:basedOn w:val="Normal"/></w:style><w:style w:type="paragraph" w:styleId="FootnoteText"><w:name w:val="footnote text"/><w:basedOn w:val="Normal"/><w:pPr><w:spacing w:after="0" w:line="240" w:lineRule="auto"/></w:pPr><w:rPr><w:sz w:val="20"/></w:rPr></w:style><w:style w:type="paragraph" w:styleId="CommentText"><w:name w:val="annotation text"/><w:basedOn w:val="Normal"/><w:rPr><w:sz w:val="20"/></w:rPr></w:style><w:style w:type="table" w:styleId="TableGrid"><w:name w:val="Table Grid"/><w:tblPr><w:tblBorders><w:top w:val="single" w:sz="4" w:space="0" w:color="auto"/><w:left w:val="single" w:sz="4" w:space="0" w:color="auto"/><w:bottom w:val="single" w:sz="4" w:space="0" w:color="auto"/><w:right w:val="single" w:sz="4" w:space="0" w:color="auto"/><w:insideH w:val="single" w:sz="4" w:space="0" w:color="auto"/><w:insideV w:val="single" w:sz="4" w:space="0" w:color="auto"/></w:tblBorders></w:tblPr></w:style></w:styles>
    """#

    /// numId 1 = bullets, numId 2 = decimal numbering.
    static let numberingXML = #"""
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <w:numbering xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:abstractNum w:abstractNumId="0"><w:multiLevelType w:val="hybridMultilevel"/><w:lvl w:ilvl="0"><w:start w:val="1"/><w:numFmt w:val="bullet"/><w:lvlText w:val="•"/><w:lvlJc w:val="left"/><w:pPr><w:ind w:left="720" w:hanging="360"/></w:pPr></w:lvl></w:abstractNum><w:abstractNum w:abstractNumId="1"><w:multiLevelType w:val="hybridMultilevel"/><w:lvl w:ilvl="0"><w:start w:val="1"/><w:numFmt w:val="decimal"/><w:lvlText w:val="%1."/><w:lvlJc w:val="left"/><w:pPr><w:ind w:left="720" w:hanging="360"/></w:pPr></w:lvl></w:abstractNum><w:num w:numId="1"><w:abstractNumId w:val="0"/></w:num><w:num w:numId="2"><w:abstractNumId w:val="1"/></w:num></w:numbering>
    """#

    /// Word's text-path shape type, used by watermarks.
    static let watermarkShapeType = ##"<v:shapetype id="_x0000_t136" coordsize="21600,21600" o:spt="136" adj="10800" path="m@7,l@8,m@5,21600l@6,21600e"><v:formulas><v:f eqn="sum #0 0 10800"/><v:f eqn="prod #0 2 1"/><v:f eqn="sum 21600 0 @1"/><v:f eqn="sum 0 0 @2"/><v:f eqn="sum 21600 0 @3"/><v:f eqn="if @0 @3 0"/><v:f eqn="if @0 21600 @1"/><v:f eqn="if @0 0 @2"/><v:f eqn="if @0 @4 21600"/><v:f eqn="mid @5 @6"/><v:f eqn="mid @8 @5"/><v:f eqn="mid @7 @8"/><v:f eqn="mid @6 @7"/><v:f eqn="sum @6 0 @5"/></v:formulas><v:path textpathok="t" o:connecttype="custom" o:connectlocs="@9,0;@10,10800;@11,21600;@12,10800" o:connectangles="270,180,90,0"/><v:textpath on="t" fitshape="t"/><v:handles><v:h position="#0,bottomRight" xrange="6629,14971"/></v:handles><o:lock v:ext="edit" text="t" shapetype="t"/></v:shapetype>"##
}

/// [Content_Types].xml editing.
struct ContentTypes {
    var xml: String
    init(_ xml: String) { self.xml = xml }

    /// A part with no `type` is covered by an extension default (images, .xml, .rels).
    mutating func add(part: String, type: String?) {
        let name = part.hasPrefix("/") ? part : "/" + part
        let ext = (name as NSString).pathExtension.lowercased()
        guard let type else {
            if let t = DocxWriter.imageTypes[ext],
               xml.range(of: #"Extension="\#(ext)""#, options: .caseInsensitive) == nil {
                insert(#"<Default Extension="\#(ext)" ContentType="\#(t)"/>"#)
            }
            return
        }
        if xml.contains(#"PartName="\#(name)""#) { return }
        insert(#"<Override PartName="\#(DocxWriter.escape(name))" ContentType="\#(type)"/>"#)
    }

    mutating func removeOverrides(where drop: (String) -> Bool) {
        let pattern = #"<Override [^>]*PartName="/([^"]+)"[^>]*/>"#
        guard let re = try? NSRegularExpression(pattern: pattern) else { return }
        let ns = xml as NSString
        var out = xml
        for m in re.matches(in: xml, range: NSRange(location: 0, length: ns.length)).reversed() {
            let name = ns.substring(with: m.range(at: 1))
            if drop(name), let r = Range(m.range, in: out) { out.removeSubrange(r) }
        }
        xml = out
    }

    private mutating func insert(_ s: String) {
        if let r = xml.range(of: "</Types>") { xml.insert(contentsOf: s, at: r.lowerBound) }
    }
}

/// Pixel size of PNG, JPEG and GIF data without decoding the image.
public enum ImageSize {
    public static func pixels(_ data: Data) -> (Int, Int)? {
        let b = [UInt8](data.prefix(256 * 1024))
        if b.count > 24, b[0] == 0x89, b[1] == 0x50 {
            func be(_ o: Int) -> Int { Int(b[o]) << 24 | Int(b[o + 1]) << 16 | Int(b[o + 2]) << 8 | Int(b[o + 3]) }
            return (be(16), be(20))
        }
        if b.count > 10, b[0] == 0x47, b[1] == 0x49 {
            return (Int(b[6]) | Int(b[7]) << 8, Int(b[8]) | Int(b[9]) << 8)
        }
        if b.count > 4, b[0] == 0xFF, b[1] == 0xD8 {
            var i = 2
            while i + 9 < b.count {
                guard b[i] == 0xFF else { i += 1; continue }
                let marker = b[i + 1]
                let len = Int(b[i + 2]) << 8 | Int(b[i + 3])
                if (0xC0...0xCF).contains(marker) && marker != 0xC4 && marker != 0xC8 && marker != 0xCC {
                    return (Int(b[i + 7]) << 8 | Int(b[i + 8]), Int(b[i + 5]) << 8 | Int(b[i + 6]))
                }
                i += 2 + len
            }
        }
        return nil
    }
}
