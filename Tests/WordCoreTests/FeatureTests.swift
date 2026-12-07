import XCTest
@testable import WordCore

/// A 2 × 1 PNG.
let tinyPNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAIAAAB7QOjdAAAAEElEQVR4nGP4z8DAwMDAAAAN/QH/0XAyCwAAAABJRU5ErkJggg==")!

func richDocument() -> WordDocument {
    var link = Run(text: "a link", underline: true, color: "0563C1")
    link.link = "https://example.com/?a=1&b=2"
    var pic = Run(text: Run.objectCharacter)
    pic.image = InlineImage(data: tinyPNG, ext: "png", widthEMU: 190500, heightEMU: 95250)
    var note = Run(text: "1")
    note.note = NoteRef(id: 1)
    note.verticalAlign = "superscript"
    var commented = Run(text: "commented text")
    commented.commentId = 7
    var inserted = Run(text: "new words")
    inserted.revision = Revision(kind: .insert, author: "Ana", date: "2026-01-02T03:04:05Z")
    var deleted = Run(text: "old words")
    deleted.revision = Revision(kind: .delete, author: "Ana", date: "2026-01-02T03:04:05Z")
    var seq = Run(text: "1")
    seq.field = FieldRef(id: 1, instruction: " SEQ Figure \\* ARABIC ")
    var math = Run(text: "a²+b²=c²", italic: true, font: "Cambria Math")
    math.mathXML = "<m:oMath><m:r><m:t>a²+b²=c²</m:t></m:r></m:oMath>"
    var sup = Run(text: "2")
    sup.verticalAlign = "superscript"
    var indented = Paragraph(runs: [Run(text: "Indented")])
    indented.leftIndentTwips = 720

    var doc = WordDocument(blocks: [
        .paragraph(Paragraph(runs: [Run(text: "See "), link, Run(text: " and a picture "), pic, Run(text: ".")])),
        .paragraph(Paragraph(runs: [Run(text: "A note"), note, Run(text: " then "), commented, Run(text: ".")])),
        .paragraph(Paragraph(runs: [Run(text: "Kept "), inserted, Run(text: " "), deleted])),
        .paragraph(Paragraph(runs: [Run(text: "Figure "), seq, Run(text: ": Caption")], styleId: "Caption")),
        .paragraph(Paragraph(runs: [Run(text: "E = mc"), sup, Run(text: " and "), math])),
        .paragraph(indented),
    ], title: "Features", author: "Ana")
    doc.page.marginTop = 1000; doc.page.marginBottom = 1100; doc.page.marginLeft = 1200; doc.page.marginRight = 1300
    doc.page.widthTwips = 8000; doc.page.heightTwips = 12000
    doc.page.landscape = true
    doc.page.columns = 2
    doc.page.lineNumbers = true
    doc.page.pageBorders = true
    doc.header = "Company header"
    doc.footer = "Confidential"
    doc.pageNumbers = true
    doc.watermark = "DRAFT"
    doc.hyphenation = true
    doc.trackChanges = true
    doc.footnotes = [Footnote(id: 1, text: "The footnote text.")]
    doc.comments = [Comment(id: 7, author: "Ben Ode", date: "2026-01-02T00:00:00Z", text: "Please check.")]
    doc.sources = [Source(tag: "Doe20", author: "Doe, Jane", title: "A Book", year: "2020", publisher: "Pub")]
    return doc
}

final class FeatureTests: XCTestCase {
    func testEveryFeatureRoundTrips() throws {
        let doc = richDocument()
        let data = DocxWriter.write(doc)
        let back = try DocxReader.read(data).document
        XCTAssertEqual(back.page, doc.page)
        XCTAssertEqual(back.header, doc.header)
        XCTAssertEqual(back.footer, doc.footer)
        XCTAssertEqual(back.pageNumbers, true)
        XCTAssertEqual(back.watermark, "DRAFT")
        XCTAssertTrue(back.hyphenation)
        XCTAssertTrue(back.trackChanges)
        XCTAssertEqual(back.footnotes, doc.footnotes)
        XCTAssertEqual(back.comments, doc.comments)
        XCTAssertEqual(back.sources, doc.sources)
        for (a, b) in zip(back.blocks, doc.blocks) { XCTAssertEqual(a, b) }
        XCTAssertEqual(back.blocks.count, doc.blocks.count)
        XCTAssertEqual(back, doc)
    }

    func testRewriteKeepsFeaturesAndDropsStaleParts() throws {
        let first = try DocxReader.read(DocxWriter.write(richDocument()))
        var doc = first.document
        // Remove the picture, the footnote and the comment; change the header.
        doc.blocks.removeFirst()
        doc.mapParagraphs { p in
            p.runs.removeAll { $0.note != nil }
            for i in p.runs.indices { p.runs[i].commentId = nil }
            p.normalize()
        }
        doc.header = "New header"
        let second = DocxWriter.write(doc, basedOn: first)
        let zip = try ZipArchive(data: second)
        XCTAssertFalse(zip.order.contains { $0.contains("/media/") }, "unreferenced picture kept: \(zip.order)")
        XCTAssertNil(zip.entries["word/footnotes.xml"])
        XCTAssertNil(zip.entries["word/comments.xml"])
        let types = zip.string("[Content_Types].xml") ?? ""
        XCTAssertFalse(types.contains("footnotes"), types)
        let back = try DocxReader.read(second)
        XCTAssertEqual(back.document.header, "New header")
        XCTAssertEqual(back.document.blocks, doc.blocks)
        XCTAssertEqual(back.document.sources, doc.sources)
        // Every relationship target exists.
        for (name, bytes) in zip.entries where name.hasSuffix(".rels") {
            let owner = DocxWriter.ownerPart(ofRels: name)
            for r in Package.rels(bytes) where !r.external {
                XCTAssertNotNil(zip.entries[Package.resolve(r.target, from: owner)], "\(name) -> \(r.target)")
            }
        }
        // And a third save on top is stable.
        let third = DocxWriter.write(back.document, basedOn: back)
        XCTAssertEqual(try DocxReader.read(third).document, back.document)
    }

    func testOfficeMathKeptWhileUnchanged() throws {
        let omml = #"<m:oMath><m:f><m:num><m:r><m:t>1</m:t></m:r></m:num><m:den><m:r><m:t>2</m:t></m:r></m:den></m:f></m:oMath>"#
        let xml = #"<w:document xmlns:w="\#(DocxWriter.wNS)" xmlns:m="http://schemas.openxmlformats.org/officeDocument/2006/math"><w:body><w:p>\#(omml)</w:p></w:body></w:document>"#
        let doc = try DocxReader.parseDocumentXML(Data(xml.utf8))
        guard case .paragraph(let p) = doc.blocks[0], let r = p.runs.first else { return XCTFail() }
        XCTAssertEqual(r.text, "12")
        XCTAssertEqual(r.mathXML, omml)
        XCTAssertEqual(DocxWriter.mathXML(r.mathXML!, r.text), omml)
        XCTAssertEqual(DocxWriter.mathXML(r.mathXML!, "x"), "<m:oMath><m:r><m:t>x</m:t></m:r></m:oMath>")
    }

    func testTextBoxesAndFallbackAreReadOnce() throws {
        let xml = #"""
        <w:document xmlns:w="\#(DocxWriter.wNS)" xmlns:mc="m"><w:body><w:p><w:r><w:t>Outer</w:t></w:r><w:r><mc:AlternateContent><mc:Choice><w:drawing><w:txbxContent><w:p><w:r><w:t>Boxed</w:t></w:r></w:p></w:txbxContent></w:drawing></mc:Choice><mc:Fallback><w:pict><w:txbxContent><w:p><w:r><w:t>Boxed</w:t></w:r></w:p></w:txbxContent></w:pict></mc:Fallback></mc:AlternateContent></w:r><w:r><w:t> end</w:t></w:r></w:p></w:body></w:document>
        """#
        let doc = try DocxReader.parseDocumentXML(Data(xml.utf8))
        XCTAssertEqual(doc.plainText, "Outer end\nBoxed")
    }

    func testDamagedXMLStillOpens() throws {
        var w = ZipWriter()
        w.add("[Content_Types].xml", DocxWriter.defaultTypes)
        w.add("word/document.xml", "<w:document><w:body><w:p><w:r><w:t>Saved &amp; kept</w:t></w:r></w:p><w:p><w:r><w:t>broken")
        let doc = try DocxReader.read(w.finish()).document
        XCTAssertEqual(doc.plainText, "Saved & kept\nbroken")
    }

    func testImageSize() {
        XCTAssertEqual(ImageSize.pixels(tinyPNG)?.0, 2)
        XCTAssertEqual(ImageSize.pixels(tinyPNG)?.1, 1)
    }

    func testAcceptAndReject() {
        var a = richDocument(), r = richDocument()
        a.acceptAllRevisions()
        r.rejectAllRevisions()
        XCTAssertTrue(a.plainText.contains("Kept new words "))
        XCTAssertFalse(a.plainText.contains("old words"))
        XCTAssertTrue(r.plainText.contains("Kept  old words"))
        XCTAssertFalse(r.plainText.contains("new words"))
    }

    func testCSVAndMailMerge() {
        let csv = "\u{FEFF}Name,City\r\n\"Doe, Jane\",Paris\r\nBob,\"New \"\"York\"\"\"\r\n"
        let (fields, recs) = CSV.records(csv)
        XCTAssertEqual(fields, ["Name", "City"])
        XCTAssertEqual(recs, [["Name": "Doe, Jane", "City": "Paris"], ["Name": "Bob", "City": "New \"York\""]])
        XCTAssertEqual(CSV.parse("a;b\n1;2"), [["a", "b"], ["1", "2"]])
        let template = WordDocument(blocks: [.paragraph(Paragraph(runs: [Run(text: "Dear «Name» of "), Run(text: "«City»", bold: true)]))])
        let merged = MailMerge.merge(template, records: recs)
        XCTAssertEqual(merged.plainText, "Dear Doe, Jane of Paris\n\u{0C}\nDear Bob of New \"York\"")
        // A marker split over two runs.
        let split = WordDocument(blocks: [.paragraph(Paragraph(runs: [Run(text: "Hi «Na"), Run(text: "me»!", italic: true)]))])
        XCTAssertEqual(MailMerge.merge(split, records: [["Name": "Al"]]).plainText, "Hi Al!")
    }

    func testCompare() {
        let a = WordDocument(blocks: ["Same line", "The quick brown fox", "Removed"].map { .paragraph(Paragraph(runs: [Run(text: $0)])) })
        let b = WordDocument(blocks: ["Same line", "The slow brown fox", "Added"].map { .paragraph(Paragraph(runs: [Run(text: $0)])) })
        let c = Compare.compare(original: a, revised: b, author: "X", date: "")
        var accepted = c, rejected = c
        accepted.acceptAllRevisions()
        rejected.rejectAllRevisions()
        XCTAssertEqual(accepted.plainText, b.plainText)
        XCTAssertEqual(rejected.plainText, a.plainText)
        guard case .paragraph(let p) = c.blocks[1] else { return XCTFail() }
        XCTAssertEqual(p.runs.map(\.text), ["The ", "quick ", "slow ", "brown fox"])
    }

    func testLabelsAndEnvelope() throws {
        let layout = Mailings.LabelLayout.all[0]
        let doc = Mailings.labels(["A\nB"], layout: layout)
        guard case .table(let t) = doc.blocks[0] else { return XCTFail() }
        XCTAssertEqual(t.rows.count, 10)
        XCTAssertEqual(t.rows[0].count, 3)
        XCTAssertEqual(t.rows[9][2].paragraphs.map(\.text), ["A", "B"])
        let many = Mailings.labels((1...31).map(String.init), layout: layout)
        XCTAssertEqual(many.blocks.count, 3)
        let back = try DocxReader.read(DocxWriter.write(many)).document
        guard case .table(let t2) = back.blocks[2] else { return XCTFail() }
        XCTAssertEqual(t2.rows[0][0].paragraphs[0].text, "31")

        let env = Mailings.envelope(delivery: "Jane Doe\n1 Main St", returnAddress: "Me", size: Mailings.EnvelopeSize.all[0])
        XCTAssertTrue(env.page.landscape)
        let envBack = try DocxReader.read(DocxWriter.write(env)).document
        XCTAssertEqual(envBack.page, env.page)
        XCTAssertEqual(envBack.blocks, env.blocks)
    }

    func testPaperNames() {
        XCTAssertEqual(PageSetup.a4.paperName, "A4 (210 × 297 mm)")
        var p = PageSetup()
        p.widthTwips = 5000
        XCTAssertNil(p.paperName)
    }

    func testLegacyCharacters() {
        let raw = "Title\rText with \u{13} PAGE \u{14}3\u{15} field\u{0C}Cell1\u{07}Cell2\u{07}\u{07}\rEnd"
        let doc = LegacyDocReader.document(from: raw)
        XCTAssertEqual(doc.plainText, "Title\nText with 3 field\n\u{0C}\nCell1\tCell2\t\nEnd")
        XCTAssertEqual(LegacyDocReader.cp1252([0x93, 0x41, 0x94]), "\u{201C}A\u{201D}")
    }

    /// Reads a .doc produced by another program ($WORDCORE_DOC_FILE) and
    /// checks it contains $WORDCORE_DOC_TEXT.
    func testExternalLegacyDoc() throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["WORDCORE_DOC_FILE"], let expect = env["WORDCORE_DOC_TEXT"] else { return }
        let doc = try LegacyDocReader.read(Data(contentsOf: URL(fileURLWithPath: path)))
        for part in expect.components(separatedBy: "|") {
            XCTAssertTrue(doc.plainText.contains(part), "missing \(part) in \(doc.plainText.prefix(300))")
        }
    }

    /// Writes the rich sample to $WORDCORE_EXPORT_DIR for LibreOffice checks.
    func testExportRichSample() throws {
        guard let dir = ProcessInfo.processInfo.environment["WORDCORE_EXPORT_DIR"] else { return }
        try DocxWriter.write(richDocument()).write(to: URL(fileURLWithPath: dir).appendingPathComponent("rich.docx"))
        let based = try DocxReader.read(DocxWriter.write(richDocument()))
        try DocxWriter.write(based.document, basedOn: based).write(to: URL(fileURLWithPath: dir).appendingPathComponent("rich-resaved.docx"))
    }

    /// Reads every .docx/.doc in $WORDCORE_CORPUS and checks none fails.
    func testCorpus() throws {
        // Files written by LibreOffice (.docx and Word 97 .doc) and python-docx,
        // kept in Tests/WordCoreTests/Corpus. $WORDCORE_CORPUS overrides.
        let bundled = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Corpus").path
        let dir = ProcessInfo.processInfo.environment["WORDCORE_CORPUS"] ?? bundled
        let files = try FileManager.default.contentsOfDirectory(atPath: dir).sorted()
        XCTAssertFalse(files.isEmpty)
        for f in files {
            let data = try Data(contentsOf: URL(fileURLWithPath: dir).appendingPathComponent(f))
            do {
                if f.hasSuffix(".doc") {
                    let d = try LegacyDocReader.read(data)
                    XCTAssertFalse(d.plainText.isEmpty, f)
                } else {
                    let pkg = try DocxReader.read(data)
                    XCTAssertFalse(pkg.document.plainText.isEmpty, f)
                    let again = try DocxReader.read(DocxWriter.write(pkg.document, basedOn: pkg))
                    XCTAssertEqual(again.document.plainText, pkg.document.plainText, f)
                }
            } catch { XCTFail("\(f): \(error)") }
        }
    }
}
