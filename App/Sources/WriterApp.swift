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
    /// The picker shows every file; the content decides whether it opens.
    static let anyFile: [UTType] = [.item]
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
/// not its extension: many ".doc" files are really RTF, HTML or DOCX.
enum DocumentIO {
    enum Kind: Equatable { case docx, rtf, legacyDoc, wordXML, text, pdf, unknown }

    static func kind(of data: Data) -> Kind {
        let head = [UInt8](data.prefix(4096))
        if head.starts(with: [0x50, 0x4B, 0x03, 0x04]) || head.starts(with: [0x50, 0x4B]) { return .docx }
        if head.starts(with: Array("{\\rtf".utf8)) { return .rtf }
        if head.starts(with: [0xD0, 0xCF, 0x11, 0xE0]) { return .legacyDoc }
        if head.starts(with: Array("%PDF".utf8)) { return .pdf }
        let text = String(decoding: head, as: UTF8.self)
        if text.contains("<w:wordDocument") || text.contains("schemas.microsoft.com/office/word/2003/wordml") { return .wordXML }
        // Text: no NUL bytes and valid UTF-8 (allowing a cut at the end).
        if !head.contains(0), String(data: Data(head.prefix(max(0, head.count - 4))), encoding: .utf8) != nil { return .text }
        return .unknown
    }

    static func load(_ data: Data) throws -> (WordDocument, DocxPackage?) {
        switch kind(of: data) {
        case .docx:
            let pkg = try DocxReader.read(data)
            return (pkg.document, pkg)
        case .rtf:
            let s = try NSAttributedString(data: data, options: [.documentType: NSAttributedString.DocumentType.rtf],
                                           documentAttributes: nil)
            return (AttributedConverter.document(from: s), nil)
        case .legacyDoc:
            return (try LegacyDocReader.read(data), nil)
        case .wordXML:
            return (try DocxReader.parseDocumentXML(data), nil)
        case .text:
            let text = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
            return (WordDocument(blocks: text.components(separatedBy: "\n").map {
                .paragraph(Paragraph(runs: $0.isEmpty ? [] : [Run(text: $0)]))
            }), nil)
        case .pdf:
            throw OpenError.pdf
        case .unknown:
            throw OpenError.unknownFormat
        }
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

enum OpenError: LocalizedError {
    case pdf, unknownFormat
    var errorDescription: String? {
        switch self {
        case .pdf: return "This is a PDF file. PDFs can be printed and shared, but not edited here."
        case .unknownFormat: return "This file is not a Word, RTF or text document."
        }
    }
}

extension LegacyDocError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .encrypted: return "This Word 97–2003 document is password-protected. Remove the password in Word, WPS Office or OfficeSuite, then open it here."
        case .notCompoundFile, .noWordStream: return "This .doc file is not a Word document."
        case .damaged(let part): return "This Word 97–2003 document is damaged (\(part))."
        }
    }
}

extension DocxError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .missingMainDocument: return "This file is a ZIP package but has no Word document inside."
        case .xml(let m): return "The document text could not be read: \(m)"
        }
    }
}

extension ZipError: LocalizedError {
    public var errorDescription: String? { "This Word file is damaged or incomplete (\(self)). Try saving it again in the app that made it." }
}
