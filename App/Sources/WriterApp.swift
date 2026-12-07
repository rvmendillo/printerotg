import SwiftUI
import UniformTypeIdentifiers
import WordCore

// Word file types are declared by iOS itself; the app must not redeclare
// them, or the document browser refuses to open files ("Unable to Import
// Document", DocumentManager error 1).
extension UTType {
    static let docx = UTType("org.openxmlformats.wordprocessingml.document") ?? .data
    static let dotx = UTType("org.openxmlformats.wordprocessingml.template") ?? .data
    static let docm = UTType("org.openxmlformats.wordprocessingml.document.macroenabled") ?? .data
    static let legacyDoc = UTType("com.microsoft.word.doc") ?? .data
}

@main
struct WriterApp: App {
    init() {
        if ProcessInfo.processInfo.environment["UITEST_SEED_SAMPLE"] != nil { Self.seedSample() }
    }

    /// UI tests only: puts a sample .docx in the app's Documents folder so the
    /// test can open it through the document browser.
    private static func seedSample() {
        let doc = WordDocument(blocks: [
            .paragraph(Paragraph(runs: [Run(text: "Quarterly Report", bold: true, halfPoints: 32)], styleId: "Heading1")),
            .paragraph(Paragraph(runs: [Run(text: "Plain and "), Run(text: "italic", italic: true), Run(text: " text.")])),
            .paragraph(Paragraph(runs: [Run(text: "First bullet")], numberingId: 1)),
        ], title: "Sample")
        guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        try? DocxWriter.write(doc).write(to: dir.appendingPathComponent("Sample.docx"))
    }

    var body: some Scene {
        DocumentGroup(newDocument: WordFile()) { config in
            EditorScreen(file: config.$document)
        }
    }
}

/// File wrapper for every format the app opens. .docx/.dotx/.docm keep their
/// original package so unsupported parts survive saving; .doc (Word 97–2003
/// binary) is detected and the user is told to convert it (see README).
struct WordFile: FileDocument {
    static var readableContentTypes: [UTType] { [.docx, .dotx, .docm, .legacyDoc, .rtf, .plainText] }
    static var writableContentTypes: [UTType] { [.docx, .rtf, .plainText] }

    var document: WordDocument
    var package: DocxPackage?

    init() {
        document = WordDocument(blocks: [.paragraph(Paragraph())])
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        let type = configuration.contentType
        if type.conforms(to: .docx) || type.conforms(to: .dotx) || type.conforms(to: .docm) {
            let pkg = try DocxReader.read(data)
            package = pkg
            document = pkg.document
        } else if type.conforms(to: .legacyDoc) {
            // OLE compound files start D0 CF 11 E0. Some ".doc" files are really RTF or DOCX.
            if data.starts(with: [0x50, 0x4B]) {
                let pkg = try DocxReader.read(data)
                package = pkg
                document = pkg.document
            } else if data.starts(with: Array("{\\rtf".utf8)) {
                document = try AttributedConverter.document(from: Self.attributed(data, .rtf))
            } else {
                throw LegacyDocError.binaryWord97
            }
        } else if type.conforms(to: .rtf) {
            document = try AttributedConverter.document(from: Self.attributed(data, .rtf))
        } else {
            let text = String(decoding: data, as: UTF8.self)
            document = WordDocument(blocks: text.components(separatedBy: "\n").map {
                .paragraph(Paragraph(runs: [Run(text: $0)]))
            })
        }
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        let type = configuration.contentType
        if type.conforms(to: .rtf) {
            let s = AttributedConverter.attributed(from: document)
            let data = try s.data(from: NSRange(location: 0, length: s.length),
                                  documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
            return FileWrapper(regularFileWithContents: data)
        }
        if type.conforms(to: .plainText) {
            return FileWrapper(regularFileWithContents: Data(document.plainText.utf8))
        }
        return FileWrapper(regularFileWithContents: DocxWriter.write(document, basedOn: package))
    }

    private static func attributed(_ data: Data, _ type: NSAttributedString.DocumentType) throws -> NSAttributedString {
        try NSAttributedString(data: data, options: [.documentType: type], documentAttributes: nil)
    }
}

enum LegacyDocError: LocalizedError {
    case binaryWord97
    var errorDescription: String? {
        "This is a Word 97–2003 binary .doc file. Open it in Word, WPS Office or OfficeSuite and save as .docx, then open it here."
    }
}
