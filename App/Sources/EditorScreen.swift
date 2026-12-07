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
    @Published private(set) var lastSaved: Date?
    private(set) var package: DocxPackage?
    private var dirty = false
    private var saveTask: Task<Void, Never>?

    init(url: URL) {
        self.url = url
        do {
            let data = try Data(contentsOf: url)
            Diagnostics.log("open \(url.lastPathComponent) size=\(data.count)")
            let loaded = try DocumentIO.load(data)
            document = loaded.0
            package = loaded.1
            if document.blocks.isEmpty { document.blocks = [.paragraph(Paragraph())] }
        } catch {
            Diagnostics.log("open failed \(url.lastPathComponent): \(error)")
            loadError = error.localizedDescription
        }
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

    func save() {
        guard dirty, loadError == nil else { return }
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
    weak var textView: UITextView?
    @Published var wordCount = 0
    @Published var readMode = false { didSet { textView?.isEditable = !readMode } }
    @Published var pageColor: UIColor = .systemBackground { didSet { textView?.backgroundColor = pageColor } }
    let speech = AVSpeechSynthesizer()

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

    func clearFormatting() {
        apply { s, r in
            for k: NSAttributedString.Key in [.underlineStyle, .strikethroughStyle, .backgroundColor] { s.removeAttribute(k, range: r) }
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
        apply(range: r) { s, r in
            s.enumerateAttribute(.paragraphStyle, in: r) { v, sub, _ in
                let ps = ((v as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
                ps.alignment = a
                s.addAttribute(.paragraphStyle, value: ps, range: sub)
            }
        }
    }

    func setStyle(_ id: String?) {
        guard let r = paragraphRange else { return }
        apply(range: r) { s, r in
            if let id { s.addAttribute(AttributedConverter.styleKey, value: id, range: r) }
            else { s.removeAttribute(AttributedConverter.styleKey, range: r) }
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
            ? tv.textStorage.attribute(AttributedConverter.listKey, at: whole.location, effectiveRange: nil) as? String : nil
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
                if len > 0 { tv.textStorage.removeAttribute(AttributedConverter.listKey, range: body) }
            } else {
                var attrs = tv.typingAttributes
                attrs[AttributedConverter.listKey] = "\(numId):0"
                tv.textStorage.insert(NSAttributedString(string: numId == 1 ? "•\t" : "–\t", attributes: attrs), at: start)
                tv.textStorage.addAttribute(AttributedConverter.listKey, value: "\(numId):0",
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
        // NSNull in `extra` means "remove this attribute".
        for (k, v) in extra { attrs[k] = v is NSNull ? nil : v }
        let r = tv.selectedRange
        tv.textStorage.replaceCharacters(in: r, with: NSAttributedString(string: text, attributes: attrs))
        tv.selectedRange = NSRange(location: r.location + (text as NSString).length, length: 0)
        changed()
    }

    /// Text before the cursor ends a line, so inserted blocks start on their own line.
    private var atLineStart: Bool {
        guard let tv = textView, tv.selectedRange.location > 0 else { return true }
        return (tv.textStorage.string as NSString).character(at: tv.selectedRange.location - 1) == 10
    }

    func insertPageBreak() {
        insert((atLineStart ? "" : "\n") + AttributedConverter.pageBreak + "\n",
               attributes: [AttributedConverter.styleKey: NSNull()])
    }

    func insertTable(rows: Int, columns: Int) {
        guard rows > 0, columns > 0 else { return }
        let row = (1...columns).map { "Cell \($0)" }.joined(separator: "\t")
        let body = (0..<rows).map { _ in row }.joined(separator: "\n")
        if !atLineStart { insert("\n") }
        insert(body, attributes: [AttributedConverter.styleKey: "wc.table"])
        insert("\n", attributes: [AttributedConverter.styleKey: NSNull()])
    }

    /// Builds a table of contents from Title / Heading 1 / Heading 2 paragraphs.
    func insertTableOfContents() {
        guard let tv = textView else { return }
        var lines: [String] = []
        let s = tv.textStorage
        (s.string as NSString).enumerateSubstrings(in: NSRange(location: 0, length: s.length), options: .byParagraphs) { sub, r, _, _ in
            guard let sub, !sub.isEmpty, let style = s.attribute(AttributedConverter.styleKey, at: r.location, effectiveRange: nil) as? String
            else { return }
            switch style {
            case "Heading1", "Title": lines.append(sub)
            case "Heading2": lines.append("    " + sub)
            default: break
            }
        }
        if !atLineStart { insert("\n") }
        insert("Contents\n", attributes: [AttributedConverter.styleKey: "Heading1",
                                         .font: AttributedConverter.font(for: Run(text: ""), style: "Heading1")])
        let body = lines.isEmpty ? "(Add Heading 1 or Heading 2 styles to build the contents.)" : lines.joined(separator: "\n")
        insert(body + "\n", attributes: [.font: AttributedConverter.font(for: Run(text: ""), style: nil)])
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
        tv.textStorage.beginEditing()
        var search = NSRange(location: 0, length: tv.textStorage.length)
        while true {
            let r = (tv.textStorage.string as NSString).range(of: find, options: .caseInsensitive, range: search)
            if r.location == NSNotFound { break }
            tv.textStorage.replaceCharacters(in: r, with: replacement)
            count += 1
            let next = r.location + (replacement as NSString).length
            search = NSRange(location: next, length: tv.textStorage.length - next)
        }
        tv.textStorage.endEditing()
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

    var selectedWord: String? {
        guard let tv = textView, tv.selectedRange.length > 0 else { return nil }
        return (tv.text as NSString).substring(with: tv.selectedRange)
    }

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
            } else {
                Ribbon(model: model, controller: controller)
                Divider()
                RichTextView(model: model, controller: controller)
                StatusBar(model: model, controller: controller)
            }
        }
        .navigationTitle(url.deletingPathExtension().lastPathComponent)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { Diagnostics.log("editor shown \(url.lastPathComponent) blocks=\(model.document.blocks.count)") }
        .onDisappear { model.save(); controller.speech.stopSpeaking(at: .immediate) }
        .onChange(of: phase) { _, p in if p != .active { model.save() } }
    }
}

struct StatusBar: View {
    @ObservedObject var model: EditorDocument
    @ObservedObject var controller: EditorController

    var body: some View {
        HStack {
            Text("\(controller.wordCount) words")
            Spacer()
            Text(model.document.page.widthTwips == 11906 ? "A4" : "Letter")
            if model.document.page.landscape { Text("· Landscape") }
            Spacer()
            if let s = model.lastSaved { Text("Saved \(s.formatted(date: .omitted, time: .shortened))") }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(.bar)
    }
}

struct RichTextView: UIViewRepresentable {
    @ObservedObject var model: EditorDocument
    let controller: EditorController

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.attributedText = AttributedConverter.attributed(from: model.document)
        tv.delegate = context.coordinator
        tv.allowsEditingTextAttributes = true
        tv.textContainerInset = UIEdgeInsets(top: 24, left: 20, bottom: 24, right: 20)
        tv.backgroundColor = controller.pageColor
        controller.textView = tv
        tv.inputAccessoryView = FormatBar.make(controller)
        let count = Self.words(tv.text)
        DispatchQueue.main.async { controller.wordCount = count }
        return tv
    }

    func updateUIView(_ uiView: UITextView, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    static func words(_ s: String) -> Int {
        s.split { $0.isWhitespace || $0.isNewline }.count
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        let parent: RichTextView
        init(_ p: RichTextView) { parent = p }
        func textViewDidChange(_ tv: UITextView) {
            let doc = AttributedConverter.document(from: tv.attributedText, keeping: parent.model.document)
            let count = RichTextView.words(tv.text)
            Task { @MainActor in
                parent.model.changed(doc)
                parent.controller.wordCount = count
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
