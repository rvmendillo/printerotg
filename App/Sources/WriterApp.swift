import SwiftUI
import UniformTypeIdentifiers
import WordCore

// Word file types are declared by iOS itself; the app must not redeclare them.
extension UTType {
    static let docx = UTType("org.openxmlformats.wordprocessingml.document") ?? .data
    static let dotx = UTType("org.openxmlformats.wordprocessingml.template") ?? .data
    static let docm = UTType("org.openxmlformats.wordprocessingml.document.macroenabled") ?? .data
    static let legacyDoc = UTType("com.microsoft.word.doc") ?? .data
    static let openable: [UTType] = [.docx, .dotx, .docm, .legacyDoc, .rtf, .plainText]
}

@main
struct WriterApp: App {
    @StateObject private var library = Library()

    init() {
        Diagnostics.log(Diagnostics.launchReport())
        if ProcessInfo.processInfo.environment["UITEST_SEED_SAMPLE"] != nil { Self.seedSample() }
    }

    /// UI tests only: puts a sample .docx in the library.
    private static func seedSample() {
        let doc = WordDocument(blocks: [
            .paragraph(Paragraph(runs: [Run(text: "Quarterly Report", bold: true, halfPoints: 32)], styleId: "Heading1")),
            .paragraph(Paragraph(runs: [Run(text: "Plain and "), Run(text: "italic", italic: true), Run(text: " text.")])),
            .paragraph(Paragraph(runs: [Run(text: "First bullet")], numberingId: 1)),
        ], title: "Sample")
        try? DocxWriter.write(doc).write(to: Library.folder.appendingPathComponent("Sample.docx"))
    }

    var body: some Scene {
        WindowGroup {
            LibraryView()
                .environmentObject(library)
                // Files shared from Files, Mail, WPS Office, OfficeSuite… ("Open in").
                .onOpenURL { url in library.importCopy(of: url, openAfter: true) }
        }
    }
}

/// Reads and writes documents. The format is detected from the file's bytes,
/// not its extension: many ".doc" files are really RTF or DOCX.
enum DocumentIO {
    static func load(_ data: Data) throws -> (WordDocument, DocxPackage?) {
        if data.starts(with: [0x50, 0x4B]) {                       // ZIP: .docx/.dotx/.docm
            let pkg = try DocxReader.read(data)
            return (pkg.document, pkg)
        }
        if data.starts(with: Array("{\\rtf".utf8)) {
            let s = try NSAttributedString(data: data, options: [.documentType: NSAttributedString.DocumentType.rtf],
                                           documentAttributes: nil)
            return (AttributedConverter.document(from: s), nil)
        }
        if data.starts(with: [0xD0, 0xCF, 0x11, 0xE0]) {           // OLE: Word 97–2003 binary
            throw LegacyDocError.binaryWord97
        }
        let text = String(decoding: data, as: UTF8.self)
        return (WordDocument(blocks: text.components(separatedBy: "\n").map {
            .paragraph(Paragraph(runs: [Run(text: $0)]))
        }), nil)
    }

    enum Format: String, CaseIterable, Identifiable {
        case docx = "Word Document (.docx)"
        case rtf = "Rich Text (.rtf)"
        case txt = "Plain Text (.txt)"
        case pdf = "PDF (.pdf)"
        var id: String { rawValue }
        var ext: String { switch self { case .docx: "docx"; case .rtf: "rtf"; case .txt: "txt"; case .pdf: "pdf" } }
    }

    static func data(_ doc: WordDocument, package: DocxPackage?, as format: Format) throws -> Data {
        switch format {
        case .docx: return DocxWriter.write(doc, basedOn: package)
        case .txt: return Data(doc.plainText.utf8)
        case .pdf: return PageRenderer.pdf(doc)
        case .rtf:
            let s = AttributedConverter.attributed(from: doc)
            return try s.data(from: NSRange(location: 0, length: s.length),
                              documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
        }
    }

    /// Format to save back to, from the file's extension. Anything that is
    /// not RTF or text is saved as .docx.
    static func format(for url: URL) -> Format {
        switch url.pathExtension.lowercased() {
        case "rtf": return .rtf
        case "txt": return .txt
        default: return .docx
        }
    }
}

enum LegacyDocError: LocalizedError {
    case binaryWord97
    var errorDescription: String? {
        "This is a Word 97–2003 binary .doc file. Open it in Word, WPS Office or OfficeSuite and save it as .docx, then open it here."
    }
}
