import AVFoundation
import SwiftUI
import UIKit
import WordCore

/// The open document: a local file in the library, loaded into the model and
/// saved back automatically a moment after each change.
@MainActor
final class EditorDocument: ObservableObject {
    let url: URL
    @Published var document = WordDocument(blocks: [.paragraph(Paragraph())])
    @Published var loadError: String?
    @Published private(set) var loading = true
    @Published private(set) var lastSaved: Date?
    private(set) var package: DocxPackage?
    private var dirty = false
    private var saveTask: Task<Void, Never>?

    init(url: URL) {
        self.url = url
        Task { await load() }
    }

    /// Reads and parses off the main thread, so large files do not freeze the app.
    private func load() async {
        let url = self.url
        let result: Result<(WordDocument, DocxPackage?), Error> = await Task.detached(priority: .userInitiated) {
            Result {
                let data = try Data(contentsOf: url)
                Diagnostics.log("open \(url.lastPathComponent) size=\(data.count)")
                return try DocumentIO.load(data)
            }
        }.value
        switch result {
        case .success(let loaded):
            document = loaded.0
            package = loaded.1
            if document.blocks.isEmpty { document.blocks = [.paragraph(Paragraph())] }
            Diagnostics.log("opened \(url.lastPathComponent) blocks=\(document.blocks.count)")
        case .failure(let error):
            Diagnostics.log("open failed \(url.lastPathComponent): \(error)")
            loadError = error.localizedDescription
        }
        loading = false
    }

    /// Called on every edit. Saves 1.5 s after the last change.
    func changed(_ doc: WordDocument) {
        document = doc
        dirty = true
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled else { return }
            self?.save()
        }
    }

    /// Changes document-wide settings (page, header, sources…) and saves.
    func update(_ f: (inout WordDocument) -> Void) {
        var d = document
        f(&d)
        changed(d)
    }

    func save() {
        guard dirty, loadError == nil, !loading else { return }
        do {
            try DocumentIO.data(document, package: package, as: DocumentIO.format(for: url)).write(to: url, options: .atomic)
            dirty = false
            lastSaved = Date()
        } catch {
            Diagnostics.log("save failed \(url.lastPathComponent): \(error)")
        }
    }

    /// Writes a copy in another format into the library; returns its URL.
    func saveCopy(as format: DocumentIO.Format) throws -> URL {
        let base = url.deletingPathExtension().lastPathComponent
        var target = Library.folder.appendingPathComponent("\(base) copy").appendingPathExtension(format.ext)
        var n = 2
        while FileManager.default.fileExists(atPath: target.path) {
            target = Library.folder.appendingPathComponent("\(base) copy \(n)").appendingPathExtension(format.ext)
            n += 1
        }
        try DocumentIO.data(document, package: package, as: format).write(to: target, options: .atomic)
        return target
    }
}

/// Edits the UITextView's text storage. Ribbon and keyboard-bar buttons call this.
@MainActor
final class EditorController: ObservableObject {
    typealias K = AttributedConverter
    weak var textView: UITextView?
    weak var zoomHost: ZoomHost?
    @Published var wordCount = 0
    @Published var readMode = false { didSet { textView?.isEditable = !readMode } }
    @Published var pageColor: UIColor = .systemBackground { didSet { textView?.backgroundColor = pageColor } }
    @Published var zoom: CGFloat = 1 { didSet { zoomHost?.scale = zoom } }
    /// While on, typing and deleting are recorded as tracked changes.
    @Published var trackChanges = false
    /// Mail merge recipients from a CSV file.
    @Published var mergeFields: [String] = []
    @Published var mergeRecords: [[String: String]] = []
    let speech = AVSpeechSynthesizer()

    /// Name used for tracked changes and comments.
    var reviewer: String {
        get { UserDefaults.standard.string(forKey: "reviewerName") ?? UIDevice.current.name }
        set { UserDefaults.standard.set(newValue, forKey: "reviewerName") }
    }

    static var now: String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: Date())
    }

    // MARK: Character formatting

    func toggle(_ trait: UIFontDescriptor.SymbolicTraits) {
        mutateFont { f in
            var t = f.fontDescriptor.symbolicTraits
            if t.contains(trait) { t.remove(trait) } else { t.insert(trait) }
            return f.fontDescriptor.withSymbolicTraits(t).map { UIFont(descriptor: $0, size: f.pointSize) } ?? f
        }
    }

    func setSize(_ size: CGFloat) { mutateFont { $0.withSize(size) } }

    func grow(_ step: CGFloat) { mutateFont { $0.withSize(max(6, min(96, $0.pointSize + step))) } }

    func setFontFamily(_ family: String?, range: NSRange? = nil) {
        mutateFont(range: range) { f in
            let traits = f.fontDescriptor.symbolicTraits
            var base = family.flatMap { UIFont(name: $0, size: f.pointSize) } ?? .systemFont(ofSize: f.pointSize)
            if let d = base.fontDescriptor.withSymbolicTraits(traits) { base = UIFont(descriptor: d, size: f.pointSize) }
            return base
        }
    }

    func toggleAttribute(_ key: NSAttributedString.Key) {
        guard let tv = textView, tv.selectedRange.length > 0 else { return }
        let on = (tv.textStorage.attribute(key, at: tv.selectedRange.location, effectiveRange: nil) as? Int ?? 0) != 0
        apply { $0.addAttribute(key, value: on ? 0 : NSUnderlineStyle.single.rawValue, range: $1) }
    }

    func setColor(_ c: UIColor?) {
        apply { s, r in s.addAttribute(.foregroundColor, value: c ?? UIColor.label, range: r) }
    }

    func setHighlight(_ name: String?) {
        apply { s, r in
            if let name, let c = highlightColors[name] { s.addAttribute(.backgroundColor, value: c, range: r) }
            else { s.removeAttribute(.backgroundColor, range: r) }
        }
    }

    /// Superscript or subscript; nil returns to normal.
    func setVerticalAlign(_ v: String?) {
        apply { s, r in
            s.enumerateAttributes(in: r) { a, sub, _ in
                var font = a[.font] as? UIFont ?? .systemFont(ofSize: 11)
                var half = "-"
                if let old = a[K.vertKey] as? String {
                    let parts = old.split(separator: "|").map(String.init)
                    half = parts.count > 1 ? parts[1] : "-"
                    font = font.withSize(Int(half).map { CGFloat($0) / 2 } ?? font.pointSize / 0.65)
                } else {
                    half = "\(Int((font.pointSize * 2).rounded()))"
                }
                if let v {
                    s.addAttribute(K.vertKey, value: "\(v)|\(half)", range: sub)
                    s.addAttribute(.baselineOffset, value: v == "superscript" ? font.pointSize * 0.35 : -font.pointSize * 0.15, range: sub)
                    s.addAttribute(.font, value: font.withSize(font.pointSize * 0.65), range: sub)
                } else {
                    s.removeAttribute(K.vertKey, range: sub)
                    s.removeAttribute(.baselineOffset, range: sub)
                    s.addAttribute(.font, value: font, range: sub)
                }
            }
        }
    }

    func clearFormatting() {
        apply { s, r in
            for k: NSAttributedString.Key in [.underlineStyle, .strikethroughStyle, .backgroundColor, .baselineOffset, K.vertKey] { s.removeAttribute(k, range: r) }
            s.addAttribute(.foregroundColor, value: UIColor.label, range: r)
            s.addAttribute(.font, value: AttributedConverter.font(for: Run(text: ""), style: nil), range: r)
        }
    }

    // MARK: Paragraph formatting

    private var paragraphRange: NSRange? {
        guard let tv = textView else { return nil }
        return (tv.text as NSString).paragraphRange(for: tv.selectedRange)
    }

    func align(_ a: NSTextAlignment) {
        guard let r = paragraphRange else { return }
        mutateParagraphStyle(r) { $0.alignment = a }
    }

    func setHyphenation(_ on: Bool) {
        guard let tv = textView else { return }
        mutateParagraphStyle(NSRange(location: 0, length: tv.textStorage.length)) { $0.hyphenationFactor = on ? 1 : 0 }
    }

    private func mutateParagraphStyle(_ range: NSRange, _ f: @escaping (NSMutableParagraphStyle) -> Void) {
        apply(range: range) { s, r in
            s.enumerateAttribute(.paragraphStyle, in: r) { v, sub, _ in
                let ps = ((v as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
                f(ps)
                s.addAttribute(.paragraphStyle, value: ps, range: sub)
            }
        }
    }

    func setStyle(_ id: String?) {
        guard let r = paragraphRange else { return }
        apply(range: r) { s, r in
            if let id { s.addAttribute(K.styleKey, value: id, range: r) }
            else { s.removeAttribute(K.styleKey, range: r) }
            s.addAttribute(.font, value: AttributedConverter.font(for: Run(text: ""), style: id), range: r)
        }
    }

    /// Turns the selected paragraphs into a bulleted (1) or numbered (2) list,
    /// or back to plain paragraphs if they already are that list.
    func toggleList(_ numId: Int) {
        guard let tv = textView, let whole = paragraphRange else { return }
        let ns = tv.textStorage.string as NSString
        var starts: [Int] = []
        var loc = whole.location
        repeat {
            starts.append(loc)
            loc = NSMaxRange(ns.lineRange(for: NSRange(location: loc, length: 0)))
        } while loc < NSMaxRange(whole)
        let current = tv.textStorage.length > whole.location
            ? tv.textStorage.attribute(K.listKey, at: whole.location, effectiveRange: nil) as? String : nil
        let turningOff = current?.hasPrefix("\(numId):") == true
        tv.textStorage.beginEditing()
        // Work from the end so earlier offsets stay valid.
        for start in starts.reversed() {
            let line = ns.lineRange(for: NSRange(location: start, length: 0))
            let text = ns.substring(with: line)
            let hasMarker = text.hasPrefix("•\t") || text.hasPrefix("–\t")
            if hasMarker { tv.textStorage.deleteCharacters(in: NSRange(location: start, length: 2)) }
            let len = max(0, line.length - (hasMarker ? 2 : 0))
            let body = NSRange(location: start, length: len)
            if turningOff {
                if len > 0 { tv.textStorage.removeAttribute(K.listKey, range: body) }
            } else {
                var attrs = tv.typingAttributes
                attrs[K.listKey] = "\(numId):0"
                tv.textStorage.insert(NSAttributedString(string: numId == 1 ? "•\t" : "–\t", attributes: attrs), at: start)
                tv.textStorage.addAttribute(K.listKey, value: "\(numId):0",
                                            range: NSRange(location: start, length: len + 2))
            }
        }
        tv.textStorage.endEditing()
        changed()
    }

    // MARK: Insert

    func insert(_ text: String, attributes extra: [NSAttributedString.Key: Any] = [:]) {
        guard let tv = textView else { return }
        var attrs = tv.typingAttributes
        for k in K.objectKeys { attrs[k] = nil }
        // NSNull in `extra` means "remove this attribute".
        for (k, v) in extra { attrs[k] = v is NSNull ? nil : v }
        if trackChanges { attrs[K.revKey] = revision("i") }
        insert(NSAttributedString(string: text, attributes: attrs))
    }

    func insert(_ s: NSAttributedString) {
        guard let tv = textView else { return }
        let r = tv.selectedRange
        tv.textStorage.replaceCharacters(in: r, with: s)
        tv.selectedRange = NSRange(location: r.location + s.length, length: 0)
        changed()
    }

    /// Text before the cursor ends a line, so inserted blocks start on their own line.
    private var atLineStart: Bool {
        guard let tv = textView, tv.selectedRange.location > 0 else { return true }
        return (tv.textStorage.string as NSString).character(at: tv.selectedRange.location - 1) == 10
    }

    func insertPageBreak() {
        insert((atLineStart ? "" : "\n") + AttributedConverter.pageBreak + "\n",
               attributes: [K.styleKey: NSNull()])
    }

    func insertTable(rows: Int, columns: Int) {
        guard rows > 0, columns > 0 else { return }
        let row = (1...columns).map { "Cell \($0)" }.joined(separator: "\t")
        let body = (0..<rows).map { _ in row }.joined(separator: "\n")
        if !atLineStart { insert("\n") }
        insert(body, attributes: [K.styleKey: "wc.table"])
        insert("\n", attributes: [K.styleKey: NSNull()])
    }

    /// Inserts a picture; large photos are scaled down to keep files small.
    func insertImage(_ image: UIImage) {
        let maxSide: CGFloat = 1600
        var img = image
        if max(image.size.width, image.size.height) > maxSide {
            let k = maxSide / max(image.size.width, image.size.height)
            let size = CGSize(width: image.size.width * k, height: image.size.height * k)
            img = UIGraphicsImageRenderer(size: size).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
        }
        let opaque = img.cgImage.map { [.none, .noneSkipLast, .noneSkipFirst].contains($0.alphaInfo) } ?? false
        guard let data = opaque ? img.jpegData(compressionQuality: 0.85) : img.pngData() else { return }
        // Shown at most 6 inches wide.
        var w = img.size.width, h = img.size.height
        if w > 432 { h = h * 432 / w; w = 432 }
        let inline = InlineImage(data: data, ext: opaque ? "jpeg" : "png", widthEMU: Int(w * 12700), heightEMU: Int(h * 12700))
        guard let tv = textView else { return }
        var attrs = tv.typingAttributes
        for k in K.objectKeys { attrs[k] = nil }
        if trackChanges { attrs[K.revKey] = revision("i") }
        let s = NSMutableAttributedString(attachment: ImageAttachment(inline))
        s.addAttributes(attrs, range: NSRange(location: 0, length: s.length))
        insert(s)
    }

    /// Makes the selection a link, or inserts the link text at the cursor.
    func insertLink(_ url: String, text: String) {
        guard let tv = textView, !url.isEmpty else { return }
        var target = url.trimmingCharacters(in: .whitespaces)
        if !target.contains(":") && !target.hasPrefix("#") { target = target.contains("@") ? "mailto:" + target : "https://" + target }
        let linkAttrs: [NSAttributedString.Key: Any] = [.link: target, .foregroundColor: UIColor(hex: "0563C1")!,
                                                         .underlineStyle: NSUnderlineStyle.single.rawValue]
        if tv.selectedRange.length > 0 && text.isEmpty {
            apply { s, r in s.addAttributes(linkAttrs, range: r) }
        } else {
            insert(text.isEmpty ? url : text, attributes: linkAttrs)
        }
    }

    func insertEquation(_ linear: String) {
        guard !linear.isEmpty else { return }
        var r = Run(text: linear, italic: true, font: "Cambria Math")
        r.mathXML = ""
        insert(" ")
        insert(AttributedConverter.run(r, base: textView?.typingAttributes.filter { $0.key == .paragraphStyle } ?? [:], style: nil))
        insert(" ")
    }

    /// Footnote mark at the cursor.
    func insertFootnote(id: Int) {
        var r = Run(text: "*")
        r.note = NoteRef(id: id)
        r.verticalAlign = "superscript"
        var base = textView?.typingAttributes.filter { $0.key == .paragraphStyle } ?? [:]
        if trackChanges { base[K.revKey] = revision("i") }
        insert(AttributedConverter.run(r, base: base, style: nil))
        renumberNotes()
    }

    /// Note marks show 1, 2, 3… for footnotes and i, ii, iii… for endnotes.
    func renumberNotes() {
        guard let s = textView?.textStorage else { return }
        var marks: [(NSRange, String)] = []
        s.enumerateAttribute(K.noteKey, in: NSRange(location: 0, length: s.length)) { v, r, _ in
            if let v = v as? String { marks.append((r, v)) }
        }
        var foot = 0, end = 0
        let labels = marks.map { _, v -> String in
            if v.hasSuffix(":e") { end += 1; return Self.roman(end) }
            foot += 1
            return "\(foot)"
        }
        var replaced = false
        s.beginEditing()
        for (i, (r, _)) in marks.enumerated().reversed() where (s.string as NSString).substring(with: r) != labels[i] {
            let attrs = s.attributes(at: r.location, effectiveRange: nil)
            s.replaceCharacters(in: r, with: NSAttributedString(string: labels[i], attributes: attrs))
            replaced = true
        }
        s.endEditing()
        if replaced { changed() }
    }

    static func roman(_ n: Int) -> String {
        let table: [(Int, String)] = [(1000, "m"), (900, "cm"), (500, "d"), (400, "cd"), (100, "c"), (90, "xc"),
                                      (50, "l"), (40, "xl"), (10, "x"), (9, "ix"), (5, "v"), (4, "iv"), (1, "i")]
        var n = n, out = ""
        for (v, r) in table { while n >= v { out += r; n -= v } }
        return out
    }

    /// Ids of the footnotes still marked in the text.
    var footnoteIds: [Int] {
        guard let s = textView?.textStorage else { return [] }
        var ids: [Int] = []
        s.enumerateAttribute(K.noteKey, in: NSRange(location: 0, length: s.length)) { v, _, _ in
            if let v = v as? String, !v.hasSuffix(":e"), let id = Int(v) { ids.append(id) }
        }
        return ids
    }

    /// The next free id for a field (fields with one id form one field).
    var nextFieldId: Int {
        guard let s = textView?.textStorage else { return 1 }
        var maxId = 0
        s.enumerateAttribute(K.fieldKey, in: NSRange(location: 0, length: s.length)) { v, _, _ in
            if let v = v as? String, let id = Int(v.split(separator: "|")[0]) { maxId = max(maxId, id) }
        }
        return maxId + 1
    }

    func countFields(_ prefix: String) -> Int {
        guard let s = textView?.textStorage else { return 0 }
        var ids = Set<Int>()
        s.enumerateAttribute(K.fieldKey, in: NSRange(location: 0, length: s.length)) { v, _, _ in
            guard let v = v as? String, let bar = v.firstIndex(of: "|") else { return }
            if v[v.index(after: bar)...].trimmingCharacters(in: .whitespaces).uppercased().hasPrefix(prefix.uppercased()) {
                ids.insert(Int(v[..<bar]) ?? 0)
            }
        }
        return ids.count
    }

    func insertCitation(_ source: Source) {
        insert(source.citation, attributes: [K.fieldKey: "\(nextFieldId)| CITATION \(source.tag) \\l 1033 "])
    }

    func insertBibliography(_ sources: [Source]) {
        let id = nextFieldId
        if !atLineStart { insert("\n") }
        insert("Bibliography\n", attributes: [K.styleKey: "Heading1", .font: K.font(for: Run(text: ""), style: "Heading1"),
                                              K.fieldKey: "\(id)| BIBLIOGRAPHY "])
        let lines = sources.sorted { $0.author.localizedCompare($1.author) == .orderedAscending }.map(\.reference)
        insert((lines.isEmpty ? ["There are no sources in the current document."] : lines).joined(separator: "\n") + "\n",
               attributes: [K.styleKey: NSNull(), .font: K.font(for: Run(text: ""), style: nil), K.fieldKey: "\(id)| BIBLIOGRAPHY "])
    }

    func insertCaption(label: String, text: String) {
        let n = countFields("SEQ \(label)") + 1
        if !atLineStart { insert("\n") }
        let style: [NSAttributedString.Key: Any] = [K.styleKey: "Caption", .font: K.font(for: Run(text: ""), style: "Caption")]
        insert("\(label) ", attributes: style)
        insert("\(n)", attributes: style.merging([K.fieldKey: "\(nextFieldId)| SEQ \(label) \\* ARABIC "]) { $1 })
        insert(text.isEmpty ? "\n" : ": \(text)\n", attributes: style)
    }

    func insertMergeField(_ name: String) {
        insert(MailMerge.marker(name))
    }

    /// Builds a table of contents from Title / Heading 1 / Heading 2 paragraphs.
    func insertTableOfContents() {
        let lines = headings.map { ($0.level == 2 ? "    " : "") + $0.text }
        if !atLineStart { insert("\n") }
        let id = nextFieldId
        insert("Contents\n", attributes: [K.styleKey: "Heading1", .font: K.font(for: Run(text: ""), style: "Heading1")])
        let body = lines.isEmpty ? "(Add Heading 1 or Heading 2 styles to build the contents.)" : lines.joined(separator: "\n")
        insert(body + "\n", attributes: [K.styleKey: NSNull(), .font: K.font(for: Run(text: ""), style: nil),
                                         K.fieldKey: "\(id)| TOC \\o \"1-3\" \\h \\z \\u "])
    }

    // MARK: Navigation

    struct Heading: Identifiable { let id: Int; let text: String; let level: Int; let range: NSRange }

    var headings: [Heading] {
        guard let s = textView?.textStorage else { return [] }
        var out: [Heading] = []
        (s.string as NSString).enumerateSubstrings(in: NSRange(location: 0, length: s.length), options: .byParagraphs) { sub, r, _, _ in
            guard let sub, !sub.isEmpty, let style = s.attribute(K.styleKey, at: r.location, effectiveRange: nil) as? String else { return }
            switch style {
            case "Title", "Heading1": out.append(Heading(id: r.location, text: sub, level: 1, range: r))
            case "Heading2": out.append(Heading(id: r.location, text: sub, level: 2, range: r))
            default: break
            }
        }
        return out
    }

    func select(_ r: NSRange) {
        guard let tv = textView, NSMaxRange(r) <= tv.textStorage.length else { return }
        tv.selectedRange = r
        tv.scrollRangeToVisible(r)
    }

    // MARK: Comments

    struct CommentSpan: Identifiable { let id: Int; let quote: String; let range: NSRange }

    var commentSpans: [CommentSpan] {
        guard let s = textView?.textStorage else { return [] }
        var spans: [Int: NSRange] = [:]
        s.enumerateAttribute(K.commentKey, in: NSRange(location: 0, length: s.length)) { v, r, _ in
            guard let id = v as? Int else { return }
            spans[id] = spans[id].map { NSUnionRange($0, r) } ?? r
        }
        return spans.map { CommentSpan(id: $0.key, quote: (s.string as NSString).substring(with: $0.value), range: $0.value) }
            .sorted { $0.range.location < $1.range.location }
    }

    /// Marks the selection (or the word at the cursor) with a comment id.
    func markComment(_ id: Int) -> Bool {
        guard let tv = textView else { return false }
        var r = tv.selectedRange
        if r.length == 0 {
            let ns = tv.textStorage.string as NSString
            guard ns.length > 0 else { return false }
            r = (ns as NSString).rangeOfComposedCharacterSequences(for: NSRange(location: min(r.location, ns.length - 1), length: 1))
        }
        apply(range: r) { s, r in s.addAttribute(K.commentKey, value: id, range: r) }
        return true
    }

    func removeComment(_ id: Int) {
        guard let s = textView?.textStorage else { return }
        var ranges: [NSRange] = []
        s.enumerateAttribute(K.commentKey, in: NSRange(location: 0, length: s.length)) { v, r, _ in
            if v as? Int == id { ranges.append(r) }
        }
        s.beginEditing()
        for r in ranges { s.removeAttribute(K.commentKey, range: r) }
        s.endEditing()
        changed()
    }

    // MARK: Tracked changes

    func revision(_ kind: String) -> String { "\(kind)|\(reviewer)|\(Self.now)" }

    /// Replaces text as a tracked change: deleted text stays, struck through;
    /// new text is marked as inserted. Deleting your own insertion removes it.
    func trackedReplace(_ range: NSRange, with text: String) {
        guard let tv = textView else { return }
        let s = tv.textStorage
        var removed = 0
        s.beginEditing()
        if range.length > 0 {
            s.enumerateAttribute(K.revKey, in: range, options: .reverse) { v, r, _ in
                if let v = v as? String, v.hasPrefix("i|") {
                    s.deleteCharacters(in: r)
                    removed += r.length
                } else if (v as? String)?.hasPrefix("d|") != true {
                    s.addAttribute(K.revKey, value: revision("d"), range: r)
                }
            }
        }
        let at = range.location + range.length - removed
        if !text.isEmpty {
            var attrs = tv.typingAttributes
            for k in K.objectKeys { attrs[k] = nil }
            attrs[K.revKey] = revision("i")
            s.insert(NSAttributedString(string: text, attributes: attrs), at: at)
        }
        s.endEditing()
        tv.selectedRange = NSRange(location: text.isEmpty ? range.location : at + (text as NSString).length, length: 0)
        changed()
    }

    /// Redraws tracked-change and comment marks (drawn by MarkupLayoutManager).
    func decorate() {
        guard let tv = textView else { return }
        tv.layoutManager.invalidateDisplay(forCharacterRange: NSRange(location: 0, length: tv.textStorage.length))
    }

    // MARK: Whole-document changes

    /// Replaces the text view's content with `doc` (after accept/reject, mail merge…).
    func reload(_ doc: WordDocument) {
        guard let tv = textView else { return }
        tv.attributedText = AttributedConverter.attributed(from: doc)
        decorate()
        changed()
    }

    func currentDocument(_ model: EditorDocument) -> WordDocument {
        guard let tv = textView else { return model.document }
        return AttributedConverter.document(from: tv.attributedText, keeping: model.document)
    }

    // MARK: Edit commands

    func undo() { textView?.undoManager?.undo(); changed() }
    func redo() { textView?.undoManager?.redo(); changed() }
    func cut() { textView?.cut(nil); changed() }
    func copy() { textView?.copy(nil) }
    func paste() { textView?.paste(nil); changed() }
    func selectAll() { textView?.selectAll(nil) }

    func findAndReplace(_ find: String, _ replacement: String) -> Int {
        guard let tv = textView, !find.isEmpty else { return 0 }
        var count = 0
        var search = NSRange(location: 0, length: tv.textStorage.length)
        while true {
            let r = (tv.textStorage.string as NSString).range(of: find, options: .caseInsensitive, range: search)
            if r.location == NSNotFound { break }
            if trackChanges {
                tv.selectedRange = r
                trackedReplace(r, with: replacement)
                let next = NSMaxRange(tv.selectedRange)
                search = NSRange(location: next, length: tv.textStorage.length - next)
            } else {
                tv.textStorage.replaceCharacters(in: r, with: replacement)
                let next = r.location + (replacement as NSString).length
                search = NSRange(location: next, length: tv.textStorage.length - next)
            }
            count += 1
        }
        changed()
        return count
    }

    func find(_ text: String) {
        guard let tv = textView, !text.isEmpty else { return }
        let ns = tv.textStorage.string as NSString
        let from = NSMaxRange(tv.selectedRange)
        var r = ns.range(of: text, options: .caseInsensitive, range: NSRange(location: from, length: ns.length - from))
        if r.location == NSNotFound { r = ns.range(of: text, options: .caseInsensitive) }
        guard r.location != NSNotFound else { return }
        tv.selectedRange = r
        tv.scrollRangeToVisible(r)
    }

    // MARK: Review

    var statistics: (words: Int, characters: Int, paragraphs: Int) {
        let text = textView?.text ?? ""
        return (RichTextView.words(text), text.count, text.split(separator: "\n").filter { !$0.isEmpty }.count)
    }

    var spellingOn: Bool { textView?.spellCheckingType != .no }

    func toggleSpelling() {
        guard let tv = textView else { return }
        tv.spellCheckingType = tv.spellCheckingType == .no ? .yes : .no
        // Reloading the input view makes the change visible straight away.
        if tv.isFirstResponder { tv.resignFirstResponder(); tv.becomeFirstResponder() }
        objectWillChange.send()
    }

    func readAloud() {
        if speech.isSpeaking { speech.stopSpeaking(at: .immediate); return }
        guard let tv = textView else { return }
        let ns = tv.text as NSString
        let text = tv.selectedRange.length > 0 ? ns.substring(with: tv.selectedRange) : tv.text ?? ""
        speech.speak(AVSpeechUtterance(string: text))
    }

    var selectedText: String {
        guard let tv = textView, tv.selectedRange.length > 0 else { return "" }
        return (tv.text as NSString).substring(with: tv.selectedRange)
    }

    var selectedWord: String? { selectedText.isEmpty ? nil : selectedText }

    // MARK: Plumbing

    /// Tells the text view's delegate the text changed, so the model updates and autosaves.
    func changed() {
        guard let tv = textView else { return }
        tv.delegate?.textViewDidChange?(tv)
    }

    private func mutateFont(range: NSRange? = nil, _ f: @escaping (UIFont) -> UIFont) {
        apply(range: range) { s, r in
            s.enumerateAttribute(.font, in: r) { v, sub, _ in
                s.addAttribute(.font, value: f(v as? UIFont ?? .systemFont(ofSize: 11)), range: sub)
            }
        }
    }

    private func apply(range: NSRange? = nil, _ body: (NSTextStorage, NSRange) -> Void) {
        guard let tv = textView else { return }
        let r = range ?? tv.selectedRange
        guard r.length > 0 else { return }
        tv.textStorage.beginEditing()
        body(tv.textStorage, r)
        tv.textStorage.endEditing()
        changed()
    }
}

struct EditorScreen: View {
    let url: URL
    @StateObject private var model: EditorDocument
    @StateObject private var controller = EditorController()
    @Environment(\.scenePhase) private var phase

    init(url: URL) {
        self.url = url
        _model = StateObject(wrappedValue: EditorDocument(url: url))
    }

    var body: some View {
        VStack(spacing: 0) {
            if let e = model.loadError {
                ContentUnavailableView("Can't open this document", systemImage: "exclamationmark.triangle",
                                       description: Text(e))
            } else if model.loading {
                ProgressView("Opening…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Ribbon(model: model, controller: controller)
                Divider()
                RichTextView(model: model, controller: controller)
                StatusBar(model: model, controller: controller)
            }
        }
        .navigationTitle(url.deletingPathExtension().lastPathComponent)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { Diagnostics.log("editor shown \(url.lastPathComponent)") }
        .onDisappear { model.save(); controller.speech.stopSpeaking(at: .immediate) }
        .onChange(of: phase) { _, p in if p != .active { model.save() } }
        .onChange(of: model.loading) { _, loading in
            if !loading { controller.trackChanges = model.document.trackChanges }
        }
    }
}

struct StatusBar: View {
    @ObservedObject var model: EditorDocument
    @ObservedObject var controller: EditorController

    var body: some View {
        HStack {
            Text("\(controller.wordCount) words")
            if controller.trackChanges { Text("· Tracking").foregroundStyle(.teal) }
            Spacer()
            Text(PageSetupSheet.describe(model.document.page))
            if model.document.page.landscape { Text("· Landscape") }
            if controller.zoom != 1 { Text("· \(Int(controller.zoom * 100))%") }
            Spacer()
            if let s = model.lastSaved { Text("Saved \(s.formatted(date: .omitted, time: .shortened))") }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(.bar)
    }
}

/// Holds the text view and scales it for zoom; the text keeps its real sizes.
final class ZoomHost: UIView {
    let textView: UITextView
    var scale: CGFloat = 1 { didSet { setNeedsLayout() } }

    init(_ tv: UITextView) {
        textView = tv
        super.init(frame: .zero)
        addSubview(tv)
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        textView.transform = .identity
        textView.bounds = CGRect(x: 0, y: 0, width: bounds.width / scale, height: bounds.height / scale)
        textView.center = CGPoint(x: bounds.midX, y: bounds.midY)
        textView.transform = CGAffineTransform(scaleX: scale, y: scale)
    }
}

struct RichTextView: UIViewRepresentable {
    @ObservedObject var model: EditorDocument
    let controller: EditorController

    func makeUIView(context: Context) -> ZoomHost {
        // TextKit 1 with a layout manager that draws tracked changes and comments.
        let storage = NSTextStorage()
        let lm = MarkupLayoutManager()
        storage.addLayoutManager(lm)
        let container = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        lm.addTextContainer(container)
        let tv = UITextView(frame: .zero, textContainer: container)
        tv.attributedText = AttributedConverter.attributed(from: model.document)
        tv.delegate = context.coordinator
        tv.allowsEditingTextAttributes = true
        tv.textContainerInset = UIEdgeInsets(top: 24, left: 20, bottom: 24, right: 20)
        tv.backgroundColor = controller.pageColor
        tv.linkTextAttributes = [.foregroundColor: UIColor(hex: "0563C1")!, .underlineStyle: NSUnderlineStyle.single.rawValue]
        tv.accessibilityIdentifier = "document-text"
        controller.textView = tv
        tv.inputAccessoryView = FormatBar.make(controller)
        let host = ZoomHost(tv)
        host.scale = controller.zoom
        controller.zoomHost = host
        controller.renumberNotes()
        controller.decorate()
        let count = Self.words(tv.text)
        DispatchQueue.main.async { controller.wordCount = count }
        return host
    }

    func updateUIView(_ uiView: ZoomHost, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    static func words(_ s: String) -> Int {
        s.split { $0.isWhitespace || $0.isNewline }.count
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        let parent: RichTextView
        init(_ p: RichTextView) { parent = p }

        func textView(_ tv: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            let c = parent.controller
            guard MainActor.assumeIsolated({ c.trackChanges }) else { return true }
            MainActor.assumeIsolated { c.trackedReplace(range, with: text) }
            return false
        }

        func textViewDidChangeSelection(_ tv: UITextView) {
            // Typing next to a note, link, picture or change must not extend it.
            var a = tv.typingAttributes
            var changed = false
            for k in AttributedConverter.objectKeys where a[k] != nil { a[k] = nil; changed = true }
            if a[.baselineOffset] != nil { a[.baselineOffset] = nil; changed = true }
            if changed { tv.typingAttributes = a }
        }

        func textViewDidChange(_ tv: UITextView) {
            let doc = AttributedConverter.document(from: tv.attributedText, keeping: parent.model.document)
            let count = RichTextView.words(tv.text)
            let c = parent.controller
            Task { @MainActor in
                parent.model.changed(doc)
                c.wordCount = count
                c.decorate()
            }
        }
    }
}

/// Formatting bar shown above the keyboard. Built in UIKit because SwiftUI's
/// keyboard toolbar does not attach to a UITextView.
@MainActor
enum FormatBar {
    static func make(_ c: EditorController) -> UIView {
        func button(_ symbol: String, _ label: String, _ action: @escaping () -> Void) -> UIBarButtonItem {
            let b = UIBarButtonItem(image: UIImage(systemName: symbol), primaryAction: UIAction { _ in action() })
            b.accessibilityLabel = label
            return b
        }
        let sizes = UIMenu(title: "Font Size", children: Ribbon.fontSizes.map { s in
            UIAction(title: "\(s) pt") { _ in c.setSize(CGFloat(s)) }
        })
        let size = UIBarButtonItem(image: UIImage(systemName: "textformat.size"), menu: sizes)
        size.accessibilityLabel = "Font Size"
        let align = UIMenu(title: "Alignment", children: [
            UIAction(title: "Left", image: UIImage(systemName: "text.alignleft")) { _ in c.align(.left) },
            UIAction(title: "Center", image: UIImage(systemName: "text.aligncenter")) { _ in c.align(.center) },
            UIAction(title: "Right", image: UIImage(systemName: "text.alignright")) { _ in c.align(.right) },
            UIAction(title: "Justify", image: UIImage(systemName: "text.justify")) { _ in c.align(.justified) },
        ])
        let alignItem = UIBarButtonItem(image: UIImage(systemName: "text.alignleft"), menu: align)
        alignItem.accessibilityLabel = "Alignment"
        let flex = UIBarButtonItem.flexibleSpace()
        let bar = UIToolbar(frame: CGRect(x: 0, y: 0, width: 320, height: 44))
        bar.items = [
            button("bold", "Bold") { c.toggle(.traitBold) }, flex,
            button("italic", "Italic") { c.toggle(.traitItalic) }, flex,
            button("underline", "Underline") { c.toggleAttribute(.underlineStyle) }, flex,
            button("strikethrough", "Strikethrough") { c.toggleAttribute(.strikethroughStyle) }, flex,
            size, flex, alignItem, flex,
            button("keyboard.chevron.compact.down", "Hide Keyboard") { c.textView?.resignFirstResponder() },
        ]
        bar.sizeToFit()
        return bar
    }
}

/// Draws tracked changes (teal underline for insertions, red strike-through
/// for deletions) and comment highlights without changing the text itself.
final class MarkupLayoutManager: NSLayoutManager {
    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: CGPoint) {
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
        guard let storage = textStorage, let container = textContainers.first else { return }
        let chars = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        func rects(_ r: NSRange, _ body: @escaping (CGRect) -> Void) {
            let g = glyphRange(forCharacterRange: r, actualCharacterRange: nil)
            enumerateEnclosingRects(forGlyphRange: g, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                                    in: container) { rect, _ in
                body(rect.offsetBy(dx: origin.x, dy: origin.y))
            }
        }
        storage.enumerateAttribute(AttributedConverter.commentKey, in: chars) { v, r, _ in
            guard v != nil else { return }
            UIColor.systemOrange.withAlphaComponent(0.25).setFill()
            rects(r) { UIRectFillUsingBlendMode($0, .normal) }
        }
        storage.enumerateAttribute(AttributedConverter.revKey, in: chars) { v, r, _ in
            guard let v = v as? String else { return }
            let insert = v.hasPrefix("i|")
            (insert ? UIColor.systemTeal : UIColor.systemRed).setFill()
            rects(r) { rect in
                let y = insert ? rect.maxY - 2 : rect.midY
                UIRectFill(CGRect(x: rect.minX, y: y, width: rect.width, height: 1.5))
            }
        }
    }
}
