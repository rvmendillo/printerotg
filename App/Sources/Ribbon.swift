import SwiftUI
import UIKit
import WordCore

/// Word-style ribbon: one row of tabs, and the selected tab's commands below.
/// Commands the app cannot perform yet are shown disabled and say so, rather
/// than pretending to work.
struct Ribbon: View {
    enum Tab: String, CaseIterable, Identifiable {
        case file = "File", home = "Home", insert = "Insert", draw = "Draw", design = "Design"
        case layout = "Layout", references = "References", mailings = "Mailings"
        case review = "Review", view = "View", help = "Help"
        var id: String { rawValue }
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
    @Environment(\.dismiss) private var dismiss
    @State private var tab: Tab = .home

    // Sheets and dialogs.
    @State private var showPrint = false
    @State private var showFind = false
    @State private var showTable = false
    @State private var showProperties = false
    @State private var showStats = false
    @State private var showAbout = false
    @State private var lookUp: String?
    @State private var shareURL: URL?
    @State private var notice: String?
    @State private var findText = ""
    @State private var replaceText = ""
    @State private var rows = 3
    @State private var columns = 3

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    ForEach(Tab.allCases) { t in
                        Button(t.rawValue) { tab = t }
                            .font(.subheadline.weight(tab == t ? .semibold : .regular))
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(tab == t ? Color.accentColor.opacity(0.15) : .clear, in: Capsule())
                            .foregroundStyle(tab == t ? Color.accentColor : .primary)
                            .accessibilityIdentifier("tab-\(t.rawValue)")
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 4)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) { commands }
                    .padding(.horizontal, 8).padding(.bottom, 6)
            }
        }
        .background(.bar)
        .sheet(isPresented: $showPrint) { PrintSheet(document: model.document) }
        .sheet(item: Binding(get: { shareURL.map { Shared(url: $0) } }, set: { shareURL = $0?.url })) { ShareSheet(items: [$0.url]) }
        .sheet(item: Binding(get: { lookUp.map { Shared.Word(text: $0) } }, set: { lookUp = $0?.text })) { DefineView(term: $0.text) }
        .sheet(isPresented: $showProperties) { PropertiesView(model: model) }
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
            Text("Version \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") ?? "") (\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") ?? ""))\nOpens .docx, .dotx, .docm, .rtf and .txt. Saves .docx, .rtf, .txt and PDF.")
        }
        .alert(notice ?? "", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) { Button("OK") {} }
    }

    @ViewBuilder private var commands: some View {
        switch tab {
        case .file:
            Cmd("Save", "square.and.arrow.down") { model.save(); notice = "Saved." }
            Menu {
                ForEach(DocumentIO.Format.allCases) { f in
                    Button(f.rawValue) { saveCopy(f) }
                }
            } label: { CmdLabel("Save a Copy", "doc.on.doc") }
            Cmd("Print", "printer") { showPrint = true }
            Cmd("Share", "square.and.arrow.up") { model.save(); shareURL = model.url }
            Menu {
                ForEach(DocumentIO.Format.allCases) { f in Button(f.rawValue) { export(f) } }
            } label: { CmdLabel("Export", "arrow.up.doc") }
            Cmd("Properties", "info.circle") { showProperties = true }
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
            Cmd("Date & Time", "calendar") {
                controller.insert(Date().formatted(date: .long, time: .shortened))
            }
            Menu {
                ForEach(["©", "®", "™", "°", "±", "×", "÷", "€", "£", "¥", "§", "¶", "•", "—", "…", "→", "✓"], id: \.self) { s in
                    Button(s) { controller.insert(s) }
                }
            } label: { CmdLabel("Symbol", "character") }
            Cmd("Picture", "photo", available: false) {}
            Cmd("Shapes", "square.on.circle", available: false) {}
            Cmd("Link", "link", available: false) {}
            Cmd("Header", "rectangle.topthird.inset.filled", available: false) {}
            Cmd("Footer", "rectangle.bottomthird.inset.filled", available: false) {}
            Cmd("Page Number", "number", available: false) {}
            Cmd("Equation", "function", available: false) {}
        case .draw:
            highlightMenu
            Cmd("Pen", "pencil.tip", available: false) {}
            Cmd("Eraser", "eraser", available: false) {}
            Cmd("Ink to Text", "pencil.and.scribble", available: false) {}
        case .design:
            Menu {
                Button("Default") { applyDocumentFont(nil) }
                ForEach(Self.fonts, id: \.self) { f in Button(f) { applyDocumentFont(f) } }
            } label: { CmdLabel("Fonts", "textformat.alt") }
            Menu {
                Button("White") { controller.pageColor = .white }
                Button("Sepia") { controller.pageColor = UIColor(red: 0.98, green: 0.95, blue: 0.88, alpha: 1) }
                Button("Gray") { controller.pageColor = .systemGray6 }
                Button("System") { controller.pageColor = .systemBackground }
            } label: { CmdLabel("Page Color", "paintpalette") }
            stylesMenu
            Cmd("Watermark", "drop", available: false) {}
            Cmd("Page Borders", "square.dashed", available: false) {}
        case .layout:
            Menu {
                Button("Portrait") { setPage { $0.landscape = false } }
                Button("Landscape") { setPage { $0.landscape = true } }
            } label: { CmdLabel("Orientation", "rectangle.portrait.rotate") }
            Menu {
                Button("Letter (8.5 × 11 in)") { setPage { $0.widthTwips = 12240; $0.heightTwips = 15840 } }
                Button("A4 (210 × 297 mm)") { setPage { $0.widthTwips = 11906; $0.heightTwips = 16838 } }
                Button("Legal (8.5 × 14 in)") { setPage { $0.widthTwips = 12240; $0.heightTwips = 20160 } }
                Button("A5 (148 × 210 mm)") { setPage { $0.widthTwips = 8391; $0.heightTwips = 11906 } }
            } label: { CmdLabel("Size", "doc") }
            Menu {
                Button("Normal (1 in)") { setPage { $0.marginTwips = 1440 } }
                Button("Narrow (0.5 in)") { setPage { $0.marginTwips = 720 } }
                Button("Moderate (0.75 in)") { setPage { $0.marginTwips = 1080 } }
                Button("Wide (1.5 in)") { setPage { $0.marginTwips = 2160 } }
            } label: { CmdLabel("Margins", "rectangle.inset.filled") }
            Cmd("Break", "doc.badge.plus") { controller.insertPageBreak() }
            Cmd("Columns", "rectangle.split.2x1", available: false) {}
            Cmd("Line Numbers", "list.number", available: false) {}
            Cmd("Hyphenation", "minus", available: false) {}
        case .references:
            Cmd("Table of Contents", "list.bullet.indent") { controller.insertTableOfContents() }
            Cmd("Footnote", "text.append", available: false) {}
            Cmd("Citation", "quote.opening", available: false) {}
            Cmd("Bibliography", "books.vertical", available: false) {}
            Cmd("Caption", "text.below.photo", available: false) {}
        case .mailings:
            Cmd("Mail Merge", "envelope.badge", available: false) {}
            Cmd("Envelopes", "envelope", available: false) {}
            Cmd("Labels", "tag", available: false) {}
        case .review:
            Cmd(controller.spellingOn ? "Spelling: On" : "Spelling: Off", "textformat.abc.dottedunderline") { controller.toggleSpelling() }
            Cmd("Define", "character.book.closed") {
                if let w = controller.selectedWord { lookUp = w } else { notice = "Select a word first." }
            }
            Cmd("Word Count", "number.square") { showStats = true }
            Cmd("Read Aloud", "speaker.wave.2") { controller.readAloud() }
            Cmd("Comments", "text.bubble", available: false) {}
            Cmd("Track Changes", "pencil.and.list.clipboard", available: false) {}
            Cmd("Compare", "doc.on.doc", available: false) {}
        case .view:
            Cmd(controller.readMode ? "Edit Mode" : "Read Mode", controller.readMode ? "pencil" : "book") { controller.readMode.toggle() }
            Menu {
                Button("White") { controller.pageColor = .white }
                Button("Sepia") { controller.pageColor = UIColor(red: 0.98, green: 0.95, blue: 0.88, alpha: 1) }
                Button("System") { controller.pageColor = .systemBackground }
            } label: { CmdLabel("Page Color", "circle.lefthalf.filled") }
            Cmd("Print Preview", "doc.richtext") { export(.pdf) }
            Cmd("Navigation", "sidebar.left", available: false) {}
            Cmd("Zoom", "plus.magnifyingglass", available: false) {}
        case .help:
            Cmd("About", "info.circle") { showAbout = true }
            Cmd("Diagnostics", "stethoscope") { shareURL = Diagnostics.url }
        }
    }

    private var stylesMenu: some View {
        Menu {
            Button("Normal") { controller.setStyle(nil) }
            Button("Title") { controller.setStyle("Title") }
            Button("Heading 1") { controller.setStyle("Heading1") }
            Button("Heading 2") { controller.setStyle("Heading2") }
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

    private func setPage(_ f: (inout PageSetup) -> Void) {
        var doc = model.document
        f(&doc.page)
        model.changed(doc)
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
            shareURL = url
        } catch { notice = error.localizedDescription }
    }
}

/// One ribbon command. Unavailable commands stay visible but disabled.
struct Cmd: View {
    let title: String, symbol: String, available: Bool, action: () -> Void
    init(_ title: String, _ symbol: String, available: Bool = true, action: @escaping () -> Void) {
        self.title = title; self.symbol = symbol; self.available = available; self.action = action
    }
    var body: some View {
        Button(action: action) { CmdLabel(title, symbol, available: available) }
            .disabled(!available)
            .accessibilityLabel(available ? title : "\(title), not available yet")
    }
}

struct CmdLabel: View {
    let title: String, symbol: String, available: Bool
    init(_ title: String, _ symbol: String, available: Bool = true) {
        self.title = title; self.symbol = symbol; self.available = available
    }
    var body: some View {
        VStack(spacing: 2) {
            Image(systemName: symbol).font(.system(size: 17)).frame(height: 20)
            Text(available ? title : "\(title)\n(soon)").font(.system(size: 10)).multilineTextAlignment(.center).lineLimit(2)
        }
        .frame(minWidth: 52, minHeight: 42)
        .padding(.horizontal, 2)
        .foregroundStyle(available ? Color.primary : Color.secondary.opacity(0.6))
    }
}

/// Identifiable wrappers for sheet(item:).
struct Shared: Identifiable {
    let url: URL
    var id: URL { url }
    struct Word: Identifiable { let text: String; var id: String { text } }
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
            }
            .navigationTitle("Properties")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        var d = model.document
                        d.title = title.isEmpty ? nil : title
                        d.author = author.isEmpty ? nil : author
                        model.changed(d)
                        dismiss()
                    }
                }
            }
            .onAppear { title = model.document.title ?? ""; author = model.document.author ?? "" }
        }
    }
}
