import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WordCore

/// Word-style ribbon: one row of tabs, and the selected tab's commands below.
struct Ribbon: View {
    enum Tab: String, CaseIterable, Identifiable {
        case file = "File", home = "Home", insert = "Insert", draw = "Draw", design = "Design"
        case layout = "Layout", references = "References", mailings = "Mailings"
        case review = "Review", view = "View", help = "Help"
        var id: String { rawValue }
    }

    enum Sheet: Identifiable {
        case print, properties, pageSetup, headerFooter, sources, footnotes, comments, navigation
        case mailMerge, envelope, labels, pickImage, pickCompare
        case draw(DrawingSheet.Mode)
        case define(String)
        case share(URL)
        var id: String {
            switch self {
            case .draw(let m): return "draw-\(m.rawValue)"
            case .define(let w): return "define-\(w)"
            case .share(let u): return "share-\(u.path)"
            default: return "\(self)"
            }
        }
    }

    /// A one- or two-field text prompt.
    struct Prompt {
        var title: String
        var message = ""
        var first: String
        var second: String?
        var initial1 = ""
        var initial2 = ""
        var action: (String, String) -> Void
    }

    static let fontSizes = [8, 9, 10, 11, 12, 14, 16, 18, 20, 24, 28, 36, 48, 72]
    /// Fonts that exist on iOS, so the choice survives a save and reopen.
    static let fonts = ["Helvetica", "Arial", "Times New Roman", "Georgia", "Courier New", "Verdana", "Avenir Next", "Palatino"]
    static let colors: [(String, UIColor?)] = [
        ("Automatic", nil), ("Red", .systemRed), ("Orange", .systemOrange), ("Green", .systemGreen),
        ("Blue", .systemBlue), ("Purple", .systemPurple), ("Gray", .systemGray),
    ]

    @ObservedObject var model: EditorDocument
    @ObservedObject var controller: EditorController
    @EnvironmentObject var library: Library
    @Environment(\.dismiss) private var dismiss
    @State private var tab: Tab = .home
    @State private var sheet: Sheet?
    @State private var prompt: Prompt?
    @State private var field1 = ""
    @State private var field2 = ""
    @State private var notice: String?
    @State private var showFind = false
    @State private var showTable = false
    @State private var showStats = false
    @State private var showAbout = false
    @State private var findText = ""
    @State private var replaceText = ""
    @State private var rows = 3
    @State private var columns = 3
    @State private var photo: PhotosPickerItem?

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 2) {
                        ForEach(Tab.allCases) { t in
                            Button(t.rawValue) { tab = t; withAnimation { proxy.scrollTo(t.id, anchor: .center) } }
                                .font(.subheadline.weight(tab == t ? .semibold : .regular))
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .background(tab == t ? Color.accentColor.opacity(0.15) : .clear, in: Capsule())
                                .foregroundStyle(tab == t ? Color.accentColor : .primary)
                                .accessibilityIdentifier("tab-\(t.rawValue)")
                                .id(t.id)
                        }
                    }
                    .padding(.horizontal, 8).padding(.vertical, 4)
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) { commands }
                    .padding(.horizontal, 8).padding(.bottom, 6)
            }
        }
        .background(.bar)
        .sheet(item: $sheet) { s in sheetView(s) }
        .alert(prompt?.title ?? "", isPresented: Binding(get: { prompt != nil }, set: { if !$0 { prompt = nil } }), presenting: prompt) { p in
            TextField(p.first, text: $field1)
            if let s = p.second { TextField(s, text: $field2) }
            Button("OK") { p.action(field1, field2) }
            Button("Cancel", role: .cancel) {}
        } message: { p in Text(p.message) }
        .alert("Find and Replace", isPresented: $showFind) {
            TextField("Find", text: $findText)
            TextField("Replace with", text: $replaceText)
            Button("Find Next") { controller.find(findText) }
            Button("Replace All") { notice = "Replaced \(controller.findAndReplace(findText, replaceText)) occurrence(s)." }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Insert Table", isPresented: $showTable) {
            TextField("Rows", value: $rows, format: .number).keyboardType(.numberPad)
            TextField("Columns", value: $columns, format: .number).keyboardType(.numberPad)
            Button("Insert") { controller.insertTable(rows: min(rows, 50), columns: min(columns, 10)) }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Cells are separated by tabs while editing.") }
        .alert("Word Count", isPresented: $showStats) {
            Button("OK") {}
        } message: {
            let s = controller.statistics
            Text("Words: \(s.words)\nCharacters: \(s.characters)\nParagraphs: \(s.paragraphs)")
        }
        .alert("PrinterOTG Writer", isPresented: $showAbout) {
            Button("OK") {}
        } message: {
            Text("Version \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") ?? "") (\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") ?? ""))\nOpens .docx, .docm, .dotx, .doc (Word 97–2003, text only), Word 2003 XML, .rtf and .txt. Saves .docx, .rtf, .txt and PDF.")
        }
        .alert(notice ?? "", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) { Button("OK") {} }
        .onChange(of: photo) { _, item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self), let img = UIImage(data: data) {
                    controller.insertImage(img)
                } else {
                    notice = "Could not load that picture."
                }
                photo = nil
            }
        }
    }

    private func ask(_ p: Prompt) {
        field1 = p.initial1
        field2 = p.initial2
        prompt = p
    }

    // MARK: Commands

    @ViewBuilder private var commands: some View {
        switch tab {
        case .file:
            Cmd("Save", "square.and.arrow.down") { model.save(); notice = "Saved." }
            Menu {
                ForEach(DocumentIO.Format.allCases) { f in
                    Button(f.rawValue) { saveCopy(f) }
                }
            } label: { CmdLabel("Save a Copy", "doc.on.doc") }
            Cmd("Print", "printer") { sheet = .print }
            Cmd("Share", "square.and.arrow.up") { model.save(); sheet = .share(model.url) }
            Menu {
                ForEach(DocumentIO.Format.allCases) { f in Button(f.rawValue) { export(f) } }
            } label: { CmdLabel("Export", "arrow.up.doc") }
            Cmd("Properties", "info.circle") { sheet = .properties }
            Cmd("Close", "xmark.circle") { model.save(); dismiss() }
        case .home:
            Cmd("Undo", "arrow.uturn.backward") { controller.undo() }
            Cmd("Redo", "arrow.uturn.forward") { controller.redo() }
            Cmd("Cut", "scissors") { controller.cut() }
            Cmd("Copy", "doc.on.doc") { controller.copy() }
            Cmd("Paste", "doc.on.clipboard") { controller.paste() }
            Divider().frame(height: 36)
            Menu {
                Button("Default") { controller.setFontFamily(nil) }
                ForEach(Self.fonts, id: \.self) { f in Button(f) { controller.setFontFamily(f) } }
            } label: { CmdLabel("Font", "textformat") }
            Menu {
                ForEach(Self.fontSizes, id: \.self) { s in Button("\(s) pt") { controller.setSize(CGFloat(s)) } }
            } label: { CmdLabel("Size", "textformat.size") }
            Cmd("Grow", "textformat.size.larger") { controller.grow(2) }
            Cmd("Shrink", "textformat.size.smaller") { controller.grow(-2) }
            Cmd("Bold", "bold") { controller.toggle(.traitBold) }
            Cmd("Italic", "italic") { controller.toggle(.traitItalic) }
            Cmd("Underline", "underline") { controller.toggleAttribute(.underlineStyle) }
            Cmd("Strike", "strikethrough") { controller.toggleAttribute(.strikethroughStyle) }
            Cmd("Superscript", "textformat.superscript") { controller.setVerticalAlign("superscript") }
            Cmd("Subscript", "textformat.subscript") { controller.setVerticalAlign("subscript") }
            colorMenu
            highlightMenu
            Cmd("Clear", "eraser") { controller.clearFormatting() }
            Divider().frame(height: 36)
            Cmd("Bullets", "list.bullet") { controller.toggleList(1) }
            Cmd("Numbering", "list.number") { controller.toggleList(2) }
            Cmd("Left", "text.alignleft") { controller.align(.left) }
            Cmd("Center", "text.aligncenter") { controller.align(.center) }
            Cmd("Right", "text.alignright") { controller.align(.right) }
            Cmd("Justify", "text.justify") { controller.align(.justified) }
            Divider().frame(height: 36)
            stylesMenu
            Cmd("Find", "magnifyingglass") { showFind = true }
            Cmd("Select All", "selection.pin.in.out") { controller.selectAll() }
        case .insert:
            Cmd("Page Break", "doc.badge.plus") { controller.insertPageBreak() }
            Cmd("Table", "tablecells") { showTable = true }
            PhotosPicker(selection: $photo, matching: .images) { CmdLabel("Picture", "photo") }
                .accessibilityIdentifier("Picture")
            Cmd("Picture from Files", "photo.on.rectangle") { sheet = .pickImage }
            Menu {
                ForEach(ShapeKind.allCases) { s in Button(s.rawValue) { controller.insertImage(s.image()) } }
            } label: { CmdLabel("Shapes", "square.on.circle") }
            Cmd("Link", "link") {
                ask(Prompt(title: "Insert Link", first: "Address (https://…)", second: "Text to display",
                           initial2: controller.selectedText) { url, text in
                    controller.insertLink(url, text: text == controller.selectedText ? "" : text)
                })
            }
            Cmd("Comment", "text.bubble") { newComment() }
            Cmd("Header", "rectangle.topthird.inset.filled") { sheet = .headerFooter }
            Cmd("Footer", "rectangle.bottomthird.inset.filled") { sheet = .headerFooter }
            Cmd(model.document.pageNumbers ? "Page Number: On" : "Page Number", "number") {
                model.update { $0.pageNumbers.toggle() }
                notice = model.document.pageNumbers ? "Page numbers are shown at the bottom of each page when printed or exported." : "Page numbers removed."
            }
            Cmd("Date & Time", "calendar") { controller.insert(Date().formatted(date: .long, time: .shortened)) }
            Menu {
                ForEach(["©", "®", "™", "°", "±", "×", "÷", "€", "£", "¥", "§", "¶", "•", "—", "…", "→", "✓", "π", "Σ", "√", "∞", "≠", "≤", "≥"], id: \.self) { s in
                    Button(s) { controller.insert(s) }
                }
            } label: { CmdLabel("Symbol", "character") }
            Cmd("Equation", "function") {
                ask(Prompt(title: "Insert Equation", message: "Type it in linear form, e.g. x = (-b ± √(b²-4ac))/2a. Word shows it as an equation.",
                           first: "Equation") { eq, _ in controller.insertEquation(eq) })
            }
        case .draw:
            Cmd("Pen", "pencil.tip") { sheet = .draw(.pen) }
            Cmd("Eraser", "eraser") { sheet = .draw(.eraser) }
            Cmd("Ink to Text", "pencil.and.scribble") { sheet = .draw(.inkToText) }
            highlightMenu
        case .design:
            Menu {
                Button("Default") { applyDocumentFont(nil) }
                ForEach(Self.fonts, id: \.self) { f in Button(f) { applyDocumentFont(f) } }
            } label: { CmdLabel("Fonts", "textformat.alt") }
            pageColorMenu
            stylesMenu
            Menu {
                Button("None") { model.update { $0.watermark = nil } }
                ForEach(["CONFIDENTIAL", "DRAFT", "DO NOT COPY", "SAMPLE", "URGENT"], id: \.self) { w in
                    Button(w) { model.update { $0.watermark = w } }
                }
                Button("Custom…") {
                    ask(Prompt(title: "Watermark", first: "Text", initial1: model.document.watermark ?? "") { t, _ in
                        model.update { $0.watermark = t.isEmpty ? nil : t }
                    })
                }
            } label: { CmdLabel(model.document.watermark == nil ? "Watermark" : "Watermark: On", "drop") }
            Cmd(model.document.page.pageBorders ? "Page Borders: On" : "Page Borders", "square.dashed") {
                setPage { $0.pageBorders.toggle() }
            }
        case .layout:
            Menu {
                Button("Portrait") { setPage { $0.landscape = false } }
                Button("Landscape") { setPage { $0.landscape = true } }
            } label: { CmdLabel("Orientation", "rectangle.portrait.rotate") }
            Menu {
                ForEach(PageSetup.paperSizes, id: \.name) { s in
                    Button(s.name) { setPage { $0.widthTwips = s.width; $0.heightTwips = s.height } }
                }
                Button("Custom Size…") { sheet = .pageSetup }
            } label: { CmdLabel("Size", "doc") }
            .accessibilityIdentifier("Size")
            Menu {
                Button("Normal (1 in)") { setPage { $0.marginTwips = 1440 } }
                Button("Narrow (0.5 in)") { setPage { $0.marginTwips = 720 } }
                Button("Moderate (0.75 × 1 in)") { setPage { $0.marginTwips = 1440; $0.marginLeft = 1080; $0.marginRight = 1080 } }
                Button("Wide (2 in sides)") { setPage { $0.marginTwips = 1440; $0.marginLeft = 2880; $0.marginRight = 2880 } }
                Button("Custom Margins…") { sheet = .pageSetup }
            } label: { CmdLabel("Margins", "rectangle.inset.filled") }
            Menu {
                ForEach(1...3, id: \.self) { n in
                    Button(n == 1 ? "One" : n == 2 ? "Two" : "Three") {
                        setPage { $0.columns = n }
                        if n > 1 { notice = "Text flows in \(n) columns when printed or exported to PDF." }
                    }
                }
            } label: { CmdLabel(model.document.page.columns > 1 ? "Columns: \(model.document.page.columns)" : "Columns", "rectangle.split.2x1") }
            Cmd("Breaks", "doc.badge.plus") { controller.insertPageBreak() }
            Cmd(model.document.page.lineNumbers ? "Line Numbers: On" : "Line Numbers", "list.number") {
                setPage { $0.lineNumbers.toggle() }
                if model.document.page.lineNumbers { notice = "Line numbers are shown in the margin when printed or exported to PDF." }
            }
            Cmd(model.document.hyphenation ? "Hyphenation: On" : "Hyphenation", "minus") {
                let on = !model.document.hyphenation
                model.update { $0.hyphenation = on }
                controller.setHyphenation(on)
            }
        case .references:
            Cmd("Table of Contents", "list.bullet.indent") { controller.insertTableOfContents() }
            Menu {
                Button("Insert Footnote") { newFootnote() }
                Button("Edit Footnotes…") { sheet = .footnotes }
            } label: { CmdLabel("Footnote", "text.append") }
            Cmd("Citation", "quote.opening") { sheet = .sources }
            Cmd("Bibliography", "books.vertical") { controller.insertBibliography(model.document.sources) }
            Menu {
                ForEach(["Figure", "Table", "Equation"], id: \.self) { label in
                    Button(label) {
                        ask(Prompt(title: "Insert Caption", message: "\(label) \(controller.countFields("SEQ \(label)") + 1): …", first: "Caption text") { t, _ in
                            controller.insertCaption(label: label, text: t)
                        })
                    }
                }
            } label: { CmdLabel("Caption", "text.below.photo") }
        case .mailings:
            Cmd("Mail Merge", "envelope.badge") { sheet = .mailMerge }
            Cmd("Envelopes", "envelope") { sheet = .envelope }
            Cmd("Labels", "tag") { sheet = .labels }
        case .review:
            Cmd(controller.spellingOn ? "Spelling: On" : "Spelling: Off", "textformat.abc.dottedunderline") { controller.toggleSpelling() }
            Cmd("Define", "character.book.closed") {
                if let w = controller.selectedWord { sheet = .define(w) } else { notice = "Select a word first." }
            }
            Cmd("Word Count", "number.square") { showStats = true }
            Cmd("Read Aloud", "speaker.wave.2") { controller.readAloud() }
            Menu {
                Button("New Comment") { newComment() }
                Button("Show Comments…") { sheet = .comments }
            } label: { CmdLabel("Comments", "text.bubble") }
            Menu {
                Button(controller.trackChanges ? "Stop Tracking Changes" : "Start Tracking Changes") {
                    controller.trackChanges.toggle()
                    let on = controller.trackChanges
                    model.update { $0.trackChanges = on }
                }
                Button("Accept All Changes") { resolveRevisions(accept: true) }
                Button("Reject All Changes") { resolveRevisions(accept: false) }
                Button("Your Name…") {
                    ask(Prompt(title: "Your Name", message: "Shown on your changes and comments.", first: "Name",
                               initial1: controller.reviewer) { n, _ in if !n.isEmpty { controller.reviewer = n } })
                }
            } label: { CmdLabel(controller.trackChanges ? "Tracking: On" : "Track Changes", "pencil.and.list.clipboard") }
            Cmd("Compare", "doc.on.doc") { sheet = .pickCompare }
        case .view:
            Cmd(controller.readMode ? "Edit Mode" : "Read Mode", controller.readMode ? "pencil" : "book") { controller.readMode.toggle() }
            pageColorMenu
            Cmd("Print Preview", "doc.richtext") { export(.pdf) }
            Cmd("Navigation", "sidebar.left") { sheet = .navigation }
            Menu {
                ForEach([50, 75, 100, 125, 150, 200], id: \.self) { z in
                    Button("\(z)%") { controller.zoom = CGFloat(z) / 100 }
                }
            } label: { CmdLabel("Zoom \(Int(controller.zoom * 100))%", "plus.magnifyingglass") }
        case .help:
            Cmd("About", "info.circle") { showAbout = true }
            Cmd("Diagnostics", "stethoscope") { if let u = Diagnostics.url { sheet = .share(u) } }
        }
    }

    // MARK: Sheets

    @ViewBuilder private func sheetView(_ s: Sheet) -> some View {
        switch s {
        case .print: PrintSheet(document: model.document)
        case .properties: PropertiesView(model: model)
        case .pageSetup: PageSetupSheet(model: model)
        case .headerFooter: HeaderFooterSheet(model: model)
        case .sources: SourcesSheet(model: model, controller: controller)
        case .footnotes: FootnotesSheet(model: model, controller: controller)
        case .comments: CommentsSheet(model: model, controller: controller)
        case .navigation: NavigationSheet(controller: controller)
        case .mailMerge: MailMergeSheet(model: model, controller: controller).environmentObject(library)
        case .envelope: EnvelopeSheet(initialDelivery: controller.selectedText).environmentObject(library)
        case .labels: LabelsSheet(controller: controller, initialText: controller.selectedText).environmentObject(library)
        case .draw(let mode): DrawingSheet(mode: mode, controller: controller)
        case .define(let w): DefineView(term: w)
        case .share(let url): ShareSheet(items: [url])
        case .pickImage:
            DocumentPicker(types: [.image]) { urls in
                if let u = urls.first, let img = UIImage(contentsOfFile: u.path) { controller.insertImage(img) }
                else { notice = "Could not open that picture." }
            }
        case .pickCompare:
            DocumentPicker(types: UTType.openable + [.item]) { urls in
                guard let u = urls.first else { return }
                compare(with: u)
            }
        }
    }

    // MARK: Actions

    private func newComment() {
        ask(Prompt(title: "New Comment", message: controller.selectedText.isEmpty ? "The comment is attached to the text at the cursor." : "“\(controller.selectedText.prefix(60))”",
                   first: "Comment") { text, _ in
            guard !text.isEmpty else { return }
            let id = (model.document.comments.map(\.id) + controller.commentSpans.map(\.id)).max().map { $0 + 1 } ?? 1
            model.update { $0.comments.append(Comment(id: id, author: controller.reviewer, date: EditorController.now, text: text)) }
            if !controller.markComment(id) { notice = "Type some text first, then add a comment to it." }
        })
    }

    private func newFootnote() {
        ask(Prompt(title: "Insert Footnote", message: "The note mark goes at the cursor; the text is printed at the bottom of the page.",
                   first: "Footnote text") { text, _ in
            let id = (model.document.footnotes.map(\.id) + controller.footnoteIds).max().map { $0 + 1 } ?? 1
            model.update { $0.footnotes.append(Footnote(id: id, text: text)) }
            controller.insertFootnote(id: id)
        })
    }

    private func resolveRevisions(accept: Bool) {
        var d = controller.currentDocument(model)
        if accept { d.acceptAllRevisions() } else { d.rejectAllRevisions() }
        model.changed(d)
        controller.reload(d)
        notice = accept ? "All changes accepted." : "All changes rejected."
    }

    private func compare(with url: URL) {
        do {
            let (other, _) = try DocumentIO.load(Data(contentsOf: url))
            let result = Compare.compare(original: controller.currentDocument(model), revised: other,
                                         author: controller.reviewer, date: EditorController.now)
            library.add(result, name: "\(model.url.deletingPathExtension().lastPathComponent) compared with \(url.deletingPathExtension().lastPathComponent)")
        } catch {
            notice = "Could not compare: \(error.localizedDescription)"
        }
    }

    private var stylesMenu: some View {
        Menu {
            Button("Normal") { controller.setStyle(nil) }
            Button("Title") { controller.setStyle("Title") }
            Button("Heading 1") { controller.setStyle("Heading1") }
            Button("Heading 2") { controller.setStyle("Heading2") }
            Button("Caption") { controller.setStyle("Caption") }
        } label: { CmdLabel("Styles", "textformat.abc") }
    }

    private var colorMenu: some View {
        Menu {
            ForEach(Self.colors, id: \.0) { name, c in Button(name) { controller.setColor(c) } }
        } label: { CmdLabel("Color", "paintbrush") }
    }

    private var highlightMenu: some View {
        Menu {
            Button("None") { controller.setHighlight(nil) }
            ForEach(highlightColors.keys.sorted(), id: \.self) { k in Button(k.capitalized) { controller.setHighlight(k) } }
        } label: { CmdLabel("Highlight", "highlighter") }
    }

    private var pageColorMenu: some View {
        Menu {
            Button("White") { controller.pageColor = .white }
            Button("Sepia") { controller.pageColor = UIColor(red: 0.98, green: 0.95, blue: 0.88, alpha: 1) }
            Button("Gray") { controller.pageColor = .systemGray6 }
            Button("System") { controller.pageColor = .systemBackground }
        } label: { CmdLabel("Page Color", "paintpalette") }
    }

    private func setPage(_ f: (inout PageSetup) -> Void) {
        var p = model.document.page
        f(&p)
        model.update { $0.page = p }
    }

    private func applyDocumentFont(_ family: String?) {
        guard let tv = controller.textView else { return }
        controller.setFontFamily(family, range: NSRange(location: 0, length: tv.textStorage.length))
    }

    private func saveCopy(_ f: DocumentIO.Format) {
        do {
            let url = try model.saveCopy(as: f)
            notice = "Saved \(url.lastPathComponent) in your documents."
        } catch { notice = error.localizedDescription }
    }

    private func export(_ f: DocumentIO.Format) {
        do {
            let name = model.url.deletingPathExtension().lastPathComponent
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(name).appendingPathExtension(f.ext)
            try DocumentIO.data(model.document, package: model.package, as: f).write(to: url, options: .atomic)
            sheet = .share(url)
        } catch { notice = error.localizedDescription }
    }
}

/// One ribbon command.
struct Cmd: View {
    let title: String, symbol: String, action: () -> Void
    init(_ title: String, _ symbol: String, action: @escaping () -> Void) {
        self.title = title; self.symbol = symbol; self.action = action
    }
    var body: some View {
        Button(action: action) { CmdLabel(title, symbol) }
            .accessibilityLabel(title)
            .accessibilityIdentifier(title)
    }
}

struct CmdLabel: View {
    let title: String, symbol: String
    init(_ title: String, _ symbol: String) {
        self.title = title; self.symbol = symbol
    }
    var body: some View {
        VStack(spacing: 2) {
            Image(systemName: symbol).font(.system(size: 17)).frame(height: 20)
            Text(title).font(.system(size: 10)).multilineTextAlignment(.center).lineLimit(2)
        }
        .frame(minWidth: 52, minHeight: 42)
        .padding(.horizontal, 2)
        .foregroundStyle(Color.primary)
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

struct DefineView: UIViewControllerRepresentable {
    let term: String
    func makeUIViewController(context: Context) -> UIReferenceLibraryViewController {
        UIReferenceLibraryViewController(term: term)
    }
    func updateUIViewController(_ vc: UIReferenceLibraryViewController, context: Context) {}
}

struct PropertiesView: View {
    @ObservedObject var model: EditorDocument
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var author = ""

    var body: some View {
        NavigationStack {
            Form {
                TextField("Title", text: $title)
                TextField("Author", text: $author)
                LabeledContent("File", value: model.url.lastPathComponent)
                LabeledContent("Words", value: "\(RichTextView.words(model.document.plainText))")
                LabeledContent("Page", value: PageSetupSheet.describe(model.document.page))
            }
            .navigationTitle("Properties")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        model.update { d in
                            d.title = title.isEmpty ? nil : title
                            d.author = author.isEmpty ? nil : author
                        }
                        dismiss()
                    }
                }
            }
            .onAppear { title = model.document.title ?? ""; author = model.document.author ?? "" }
        }
    }
}
