import XCTest
@testable import WordCore

final class ZipTests: XCTestCase {
    func testCRC32KnownValue() {
        XCTAssertEqual(CRC32.checksum(Array("123456789".utf8)), 0xCBF4_3926)
    }

    func testRawInflate() throws {
        let out = try Inflate.inflate(Fixtures.rawDeflate)
        XCTAssertEqual(String(decoding: out, as: UTF8.self), String(repeating: "Hello Hello Hello deflate world! ", count: 20))
    }

    func testStoredRoundTrip() throws {
        var w = ZipWriter()
        w.add("a.txt", "alpha")
        w.add("dir/b.bin", [0, 1, 2, 255])
        let z = try ZipArchive(data: w.finish())
        XCTAssertEqual(z.order, ["a.txt", "dir/b.bin"])
        XCTAssertEqual(z.string("a.txt"), "alpha")
        XCTAssertEqual(z.entries["dir/b.bin"], [0, 1, 2, 255])
    }

    func testRejectsNonZip() {
        XCTAssertThrowsError(try ZipArchive(data: Data("not a zip file at all, really".utf8)))
    }
}

final class DocxReadTests: XCTestCase {
    func testReadsDeflatedFixture() throws {
        let pkg = try DocxReader.read(Fixtures.deflatedDocx)
        XCTAssertEqual(pkg.mainPart, "word/main.xml")
        let d = pkg.document
        XCTAssertEqual(d.title, "QR")
        XCTAssertEqual(d.author, "Ana")
        XCTAssertEqual(d.page.widthTwips, 11906)
        XCTAssertEqual(d.page.marginTwips, 1000)
        XCTAssertEqual(pkg.originalParts["word/media/keep.bin"]?.count, 1024)

        guard case .paragraph(let h) = d.blocks[0] else { return XCTFail("heading") }
        XCTAssertEqual(h.styleId, "Heading1")
        XCTAssertEqual(h.alignment, .center)
        XCTAssertEqual(h.runs, [Run(text: "Quarterly Report", bold: true, halfPoints: 32)])

        guard case .paragraph(let p) = d.blocks[1] else { return XCTFail("para") }
        XCTAssertEqual(p.runs.count, 3)
        XCTAssertEqual(p.runs[1], Run(text: "red italic", italic: true, color: "FF0000"))
        XCTAssertEqual(p.runs[2].text, "\tafter tab")
        XCTAssertFalse(p.runs[2].bold, "w:val=0 must turn bold off")

        XCTAssertEqual(d.blocks[2], .paragraph(Paragraph(runs: [Run(text: "Before")])))
        XCTAssertEqual(d.blocks[3], .pageBreak)
        XCTAssertEqual(d.blocks[4], .paragraph(Paragraph(runs: [Run(text: "After")])))

        guard case .table(let t) = d.blocks[5] else { return XCTFail("table") }
        XCTAssertEqual(t.rows.count, 2)
        XCTAssertEqual(t.rows[1][0].paragraphs[0].text, "A2 & more")
        XCTAssertEqual(t.rows[1][1].paragraphs, [Paragraph()])

        guard case .paragraph(let li) = d.blocks[6] else { return XCTFail("list") }
        XCTAssertEqual(li.numberingId, 2)
        XCTAssertEqual(li.listLevel, 1)
    }

    func testRoundTripPreservesOtherParts() throws {
        let pkg = try DocxReader.read(Fixtures.deflatedDocx)
        var doc = pkg.document
        doc.blocks.append(.paragraph(Paragraph(runs: [Run(text: "Added <by> app & co")])))
        let saved = DocxWriter.write(doc, basedOn: pkg)
        let again = try DocxReader.read(saved)
        XCTAssertEqual(again.document, doc)
        XCTAssertEqual(again.originalParts["word/media/keep.bin"], pkg.originalParts["word/media/keep.bin"])
        XCTAssertEqual(again.partOrder, pkg.partOrder)
    }

    func testFreshDocumentRoundTrip() throws {
        let doc = WordDocument(blocks: [
            .paragraph(Paragraph(runs: [Run(text: "Title")], styleId: "Title")),
            .paragraph(Paragraph(runs: [
                Run(text: "Mixed "), Run(text: "bold", bold: true),
                Run(text: " under", underline: true, font: "Times New Roman"),
                Run(text: "line1\nline2", strike: true, halfPoints: 28),
                Run(text: " marked", highlight: "yellow"),
            ], alignment: .both)),
            .paragraph(Paragraph(runs: [Run(text: "bullet")], numberingId: 1)),
            .pageBreak,
            .table(Table(rows: [[TableCell(paragraphs: [Paragraph(runs: [Run(text: "x")])])]])),
        ], page: .a4, title: "T", author: "Me")
        let data = DocxWriter.write(doc)
        let zip = try ZipArchive(data: data)
        XCTAssertEqual(zip.order.first, "[Content_Types].xml")
        for part in ["word/styles.xml", "word/numbering.xml", "word/settings.xml"] {
            XCTAssertNotNil(zip.entries[part], part)
        }
        XCTAssertEqual(try DocxReader.read(data).document, doc)
    }

    /// Writes a sample .docx to $WORDCORE_EXPORT_DIR so CI can open it in
    /// LibreOffice (see .gitlab-ci.yml). Does nothing when the variable is unset.
    func testExportSampleForExternalCheck() throws {
        guard let dir = ProcessInfo.processInfo.environment["WORDCORE_EXPORT_DIR"] else { return }
        let doc = WordDocument(blocks: [
            .paragraph(Paragraph(runs: [Run(text: "Title Text")], styleId: "Title")),
            .paragraph(Paragraph(runs: [Run(text: "plain "), Run(text: "bold", bold: true), Run(text: " red", color: "FF0000")])),
            .paragraph(Paragraph(runs: [Run(text: "bullet item")], numberingId: 1)),
            .pageBreak,
            .table(Table(rows: [[TableCell(paragraphs: [Paragraph(runs: [Run(text: "A2 & co")])])]])),
        ], page: .a4, title: "Sample")
        try DocxWriter.write(doc).write(to: URL(fileURLWithPath: dir).appendingPathComponent("sample.docx"))
    }

    /// Reads a .docx saved by another program (path in $WORDCORE_IMPORT_FILE)
    /// and checks the sample text written by testExportSampleForExternalCheck.
    func testImportExternallySavedSample() throws {
        guard let path = ProcessInfo.processInfo.environment["WORDCORE_IMPORT_FILE"] else { return }
        let pkg = try DocxReader.read(Data(contentsOf: URL(fileURLWithPath: path)))
        let text = pkg.document.plainText
        for s in ["Title Text", "plain bold red", "bullet item", "A2 & co"] { XCTAssertTrue(text.contains(s), s) }
        XCTAssertTrue(pkg.document.blocks.contains(.pageBreak))
        guard let bold = pkg.document.blocks.lazy.compactMap({ b -> Run? in
            if case .paragraph(let p) = b { return p.runs.first { $0.text == "bold" } }
            return nil
        }).first else { return XCTFail("bold run missing") }
        XCTAssertTrue(bold.bold)
        let list = pkg.document.blocks.contains { if case .paragraph(let p) = $0 { return p.numberingId != nil && p.text == "bullet item" }; return false }
        XCTAssertTrue(list, "list numbering lost")
    }

    func testEscapeDropsInvalidControlChars() {
        XCTAssertEqual(DocxWriter.escape("a\u{01}b<\"&"), "ab&lt;&quot;&amp;")
    }
}

final class PrinterTests: XCTestCase {
    func testPackBitsRoundTrip() {
        let samples: [[UInt8]] = [[], [7], [0, 0, 0, 0], [1, 2, 3], [1, 1, 2, 3, 3, 3, 4],
                                  [UInt8](repeating: 9, count: 300), (0..<300).map { UInt8($0 & 0xFF) }]
        for s in samples { XCTAssertEqual(PackBits.decode(PackBits.encode(s)), s, "\(s.prefix(8))") }
        XCTAssertEqual(PackBits.encode([0, 0, 0, 0]), [0xFD, 0])
    }

    func testDitherExtremes() {
        let black = MonoBitmap.dithered(gray: [UInt8](repeating: 0, count: 16), width: 4, height: 4, dpi: 180)
        XCTAssertTrue(black.data.allSatisfy { $0 == 0xF0 })
        let white = MonoBitmap.dithered(gray: [UInt8](repeating: 255, count: 16), width: 4, height: 4, dpi: 180)
        XCTAssertTrue(white.data.allSatisfy { $0 == 0 })
    }

    func testEscP2Stream() {
        var page = MonoBitmap(width: 16, height: 3, dpi: 360)
        page.set(0, 1); page.set(15, 1)
        let out = EscP2().encode(pages: [page])
        XCTAssertEqual(Array(out.prefix(5)), [0, 0, 0, 0x1B, 0x01])
        // Blank first row is skipped with a 1-unit vertical move (10 units at 360 dpi).
        let raster: [UInt8] = [0x1B, 0x2E, 0x01, 10, 10, 0x01, 16, 0]
        guard let r = out.firstRange(of: raster) else { return XCTFail("no raster command") }
        XCTAssertEqual(Array(out[r.upperBound..<(r.upperBound + 3)]), [0x01, 0x80, 0x01])
        XCTAssertEqual(out.filter { $0 == 0x0C }.count, 1, "one form feed per page")
        XCTAssertEqual(Array(out.suffix(2)), [0x1B, 0x40])
    }

    func testPCLStream() {
        var page = MonoBitmap(width: 8, height: 2, dpi: 300)
        page.set(0, 0)
        let s = String(decoding: PCL().encode(pages: [page]), as: UTF8.self)
        XCTAssertTrue(s.contains("\u{1B}*t300R"))
        XCTAssertTrue(s.contains("\u{1B}*r8S"))
        XCTAssertTrue(s.contains("\u{1B}*b2W"))
    }

    func testIPPHeader() {
        let req = IPP.printJob(printerURI: "ipp://p/ipp/print", jobName: "j", mimeType: "application/pdf", requestId: 5, document: [0xAA])
        XCTAssertEqual(Array(req.prefix(9)), [1, 1, 0, 2, 0, 0, 0, 5, 1])
        XCTAssertEqual(Array(req.suffix(2)), [3, 0xAA])
    }
}
