import PencilKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import Vision
import WordCore

// MARK: - Page setup (custom paper size and margins)

struct PageSetupSheet: View {
    @ObservedObject var model: EditorDocument
    @Environment(\.dismiss) private var dismiss
    @State private var metric = Locale.current.measurementSystem == .metric
    @State private var width = 0.0
    @State private var height = 0.0
    @State private var top = 0.0
    @State private var bottom = 0.0
    @State private var left = 0.0
    @State private var right = 0.0
    @State private var landscape = false
    @State private var problem: String?

    private var unit: Double { metric ? 1440 / 25.4 : 1440 }   // twips per mm / inch
    private var unitName: String { metric ? "mm" : "in" }

    static func describe(_ p: PageSetup) -> String {
        if let n = p.paperName { return String(n.split(separator: "(")[0]).trimmingCharacters(in: .whitespaces) }
        let mm = { (t: Int) in String(format: "%.0f", Double(t) / 1440 * 25.4) }
        return "\(mm(p.widthTwips)) × \(mm(p.heightTwips)) mm"
    }

    var body: some View {
        NavigationStack {
            Form {
                Picker("Units", selection: $metric) {
                    Text("Millimetres").tag(true)
                    Text("Inches").tag(false)
                }
                .pickerStyle(.segmented)
                .onChange(of: metric) { old, new in convert(from: old) }
                Section("Paper size") {
                    Menu("Preset sizes") {
                        ForEach(PageSetup.paperSizes, id: \.name) { s in
                            Button(s.name) { width = Double(s.width) / unit; height = Double(s.height) / unit }
                        }
                    }
                    number("Width", $width)
                    number("Height", $height)
                    Toggle("Landscape", isOn: $landscape)
                }
                Section("Margins") {
                    number("Top", $top)
                    number("Bottom", $bottom)
                    number("Left", $left)
                    number("Right", $right)
                }
                if let problem { Text(problem).foregroundStyle(.red) }
            }
            .navigationTitle("Page Setup")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { apply() }.accessibilityIdentifier("page-setup-done") }
            }
            .onAppear(perform: load)
        }
    }

    private func number(_ label: String, _ value: Binding<Double>) -> some View {
        HStack {
            Text(label)
            Spacer()
            TextField(label, value: value, format: .number.precision(.fractionLength(0...2)))
                .keyboardType(.decimalPad).multilineTextAlignment(.trailing).frame(width: 90)
                .accessibilityIdentifier("page-\(label.lowercased())")
            Text(unitName).foregroundStyle(.secondary)
        }
    }

    private func load() {
        let p = model.document.page
        width = Double(p.widthTwips) / unit; height = Double(p.heightTwips) / unit
        top = Double(p.marginTop) / unit; bottom = Double(p.marginBottom) / unit
        left = Double(p.marginLeft) / unit; right = Double(p.marginRight) / unit
        landscape = p.landscape
    }

    private func convert(from oldMetric: Bool) {
        let k = (oldMetric ? 1440 / 25.4 : 1440) / unit
        width *= k; height *= k; top *= k; bottom *= k; left *= k; right *= k
    }

    private func apply() {
        let t = { (v: Double) in Int((v * unit).rounded()) }
        let w = t(width), h = t(height)
        guard (720...31680).contains(w), (720...31680).contains(h) else {
            problem = "Width and height must be between \(metric ? "12.7 mm" : "0.5 in") and \(metric ? "558.8 mm" : "22 in")."
            return
        }
        let shortSide = landscape ? min(w, h) : w, longSide = landscape ? max(w, h) : h
        guard [top, bottom, left, right].allSatisfy({ $0 >= 0 }), t(left) + t(right) < shortSide - 360,
              t(top) + t(bottom) < longSide - 360 else {
            problem = "The margins leave no room for text."
            return
        }
        model.update { d in
            d.page.widthTwips = min(w, h)
            d.page.heightTwips = max(w, h)
            d.page.landscape = landscape || w > h
            d.page.marginTop = t(top); d.page.marginBottom = t(bottom)
            d.page.marginLeft = t(left); d.page.marginRight = t(right)
        }
        dismiss()
    }
}

// MARK: - Header, footer, page numbers, watermark

struct HeaderFooterSheet: View {
    @ObservedObject var model: EditorDocument
    @Environment(\.dismiss) private var dismiss
    @State private var header = ""
    @State private var footer = ""
    @State private var pageNumbers = false
    @State private var watermark = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("Header") { TextField("Text at the top of every page", text: $header, axis: .vertical).accessibilityIdentifier("header-text") }
                Section("Footer") {
                    TextField("Text at the bottom of every page", text: $footer, axis: .vertical)
                    Toggle("Page numbers", isOn: $pageNumbers)
                }
                Section("Watermark") { TextField("e.g. CONFIDENTIAL", text: $watermark) }
            }
            .navigationTitle("Header & Footer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        model.update { d in
                            d.header = header.isEmpty ? nil : header
                            d.footer = footer.isEmpty ? nil : footer
                            d.pageNumbers = pageNumbers
                            d.watermark = watermark.isEmpty ? nil : watermark
                        }
                        dismiss()
                    }
                    .accessibilityIdentifier("header-done")
                }
            }
            .onAppear {
                header = model.document.header ?? ""
                footer = model.document.footer ?? ""
                pageNumbers = model.document.pageNumbers
                watermark = model.document.watermark ?? ""
            }
        }
    }
}

// MARK: - Sources and citations

struct SourcesSheet: View {
    @ObservedObject var model: EditorDocument
    let controller: EditorController
    @Environment(\.dismiss) private var dismiss
    @State private var author = ""
    @State private var title = ""
    @State private var year = ""
    @State private var publisher = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("Sources — tap one to cite it") {
                    if model.document.sources.isEmpty { Text("No sources yet.").foregroundStyle(.secondary) }
                    ForEach(model.document.sources, id: \.tag) { s in
                        Button {
                            controller.insertCitation(s)
                            dismiss()
                        } label: {
                            VStack(alignment: .leading) {
                                Text(s.reference).foregroundStyle(.primary)
                                Text(s.citation).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .onDelete { idx in model.update { $0.sources.remove(atOffsets: idx) } }
                }
                Section("New source") {
                    TextField("Author (Last, First; Last, First)", text: $author)
                    TextField("Title", text: $title)
                    TextField("Year", text: $year).keyboardType(.numberPad)
                    TextField("Publisher", text: $publisher)
                    Button("Add Source") {
                        let base = (author.split(separator: ",").first.map(String.init) ?? "Source").filter(\.isLetter)
                        var tag = base + year.suffix(2)
                        var n = 2
                        while model.document.sources.contains(where: { $0.tag == tag }) { tag = base + year.suffix(2) + "_\(n)"; n += 1 }
                        let s = Source(tag: tag, author: author, title: title, year: year, publisher: publisher)
                        model.update { $0.sources.append(s) }
                        author = ""; title = ""; year = ""; publisher = ""
                    }
                    .disabled(author.isEmpty || title.isEmpty)
                }
            }
            .navigationTitle("Citations")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

// MARK: - Footnotes

struct FootnotesSheet: View {
    @ObservedObject var model: EditorDocument
    let controller: EditorController
    @Environment(\.dismiss) private var dismiss
    @State private var texts: [Int: String] = [:]

    var body: some View {
        NavigationStack {
            Form {
                let ids = controller.footnoteIds
                if ids.isEmpty { Text("No footnotes. Use Insert Footnote to add one at the cursor.").foregroundStyle(.secondary) }
                ForEach(Array(ids.enumerated()), id: \.element) { i, id in
                    Section("Footnote \(i + 1)") {
                        TextField("Text", text: Binding(get: { texts[id] ?? "" }, set: { texts[id] = $0 }), axis: .vertical)
                    }
                }
            }
            .navigationTitle("Footnotes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        model.update { d in
                            for (id, t) in texts {
                                if let i = d.footnotes.firstIndex(where: { $0.id == id }) { d.footnotes[i].text = t }
                                else { d.footnotes.append(Footnote(id: id, text: t)) }
                            }
                        }
                        dismiss()
                    }
                }
            }
            .onAppear { texts = Dictionary(model.document.footnotes.map { ($0.id, $0.text) }, uniquingKeysWith: { a, _ in a }) }
        }
    }
}

// MARK: - Comments

struct CommentsSheet: View {
    @ObservedObject var model: EditorDocument
    let controller: EditorController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                let spans = controller.commentSpans
                if spans.isEmpty { Text("No comments. Select text and choose New Comment.").foregroundStyle(.secondary) }
                ForEach(spans) { span in
                    let c = model.document.comments.first { $0.id == span.id }
                    Button {
                        controller.select(span.range)
                        dismiss()
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("“\(span.quote)”").font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            Text(c?.text ?? "").foregroundStyle(.primary)
                            Text("\(c?.author ?? "") · \(String((c?.date ?? "").prefix(10)))").font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    .swipeActions {
                        Button("Delete", role: .destructive) {
                            model.update { $0.comments.removeAll { $0.id == span.id } }
                            controller.removeComment(span.id)
                        }
                    }
                }
            }
            .navigationTitle("Comments")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

// MARK: - Navigation pane

struct NavigationSheet: View {
    let controller: EditorController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                let hs = controller.headings
                if hs.isEmpty { Text("Use the Title, Heading 1 and Heading 2 styles to list headings here.").foregroundStyle(.secondary) }
                ForEach(hs) { h in
                    Button(h.text) { controller.select(h.range); dismiss() }
                        .padding(.leading, h.level == 2 ? 16 : 0)
                        .font(h.level == 1 ? .headline : .body)
                }
            }
            .navigationTitle("Navigation")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

// MARK: - Mailings

struct MailMergeSheet: View {
    @ObservedObject var model: EditorDocument
    @ObservedObject var controller: EditorController
    @EnvironmentObject var library: Library
    @Environment(\.dismiss) private var dismiss
    @State private var picking = false
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button("Select Recipients (CSV file)…") { picking = true }
                    if !controller.mergeRecords.isEmpty {
                        Text("\(controller.mergeRecords.count) recipients").foregroundStyle(.secondary)
                    }
                } footer: {
                    Text("A CSV file with a header row, e.g. exported from Excel, Numbers or Contacts.")
                }
                if !controller.mergeFields.isEmpty {
                    Section("Insert Merge Field at the cursor") {
                        ForEach(controller.mergeFields, id: \.self) { f in
                            Button(MailMerge.marker(f)) { controller.insertMergeField(f); dismiss() }
                        }
                    }
                    Section {
                        Button("Finish & Merge") { merge() }
                            .disabled(controller.mergeRecords.isEmpty)
                    } footer: {
                        Text("Creates a new document with one page per recipient.")
                    }
                }
                if let problem { Text(problem).foregroundStyle(.red) }
            }
            .navigationTitle("Mail Merge")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .sheet(isPresented: $picking) {
                DocumentPicker(types: [.commaSeparatedText, .tabSeparatedText, .plainText, .text]) { urls in
                    guard let url = urls.first, let text = (try? String(contentsOf: url, encoding: .utf8))
                        ?? (try? String(contentsOf: url, encoding: .isoLatin1)) else { problem = "Could not read the file."; return }
                    let (fields, records) = CSV.records(text)
                    if fields.isEmpty { problem = "The file has no header row." }
                    controller.mergeFields = fields
                    controller.mergeRecords = records
                }
            }
        }
    }

    private func merge() {
        let merged = MailMerge.merge(controller.currentDocument(model), records: controller.mergeRecords)
        library.add(merged, name: model.url.deletingPathExtension().lastPathComponent + " Merged")
        dismiss()
    }
}

struct EnvelopeSheet: View {
    @EnvironmentObject var library: Library
    @Environment(\.dismiss) private var dismiss
    let initialDelivery: String
    @State private var delivery = ""
    @AppStorage("returnAddress") private var returnAddress = ""
    @State private var size = 0

    var body: some View {
        NavigationStack {
            Form {
                Section("Delivery address") { TextField("Name and address", text: $delivery, axis: .vertical).lineLimit(3...6) }
                Section("Return address") { TextField("Your address", text: $returnAddress, axis: .vertical).lineLimit(2...5) }
                Picker("Envelope size", selection: $size) {
                    ForEach(Mailings.EnvelopeSize.all.indices, id: \.self) { i in Text(Mailings.EnvelopeSize.all[i].name).tag(i) }
                }
            }
            .navigationTitle("Envelopes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") {
                        let doc = Mailings.envelope(delivery: delivery, returnAddress: returnAddress, size: Mailings.EnvelopeSize.all[size])
                        library.add(doc, name: "Envelope")
                        dismiss()
                    }
                    .disabled(delivery.isEmpty)
                }
            }
            .onAppear { delivery = initialDelivery }
        }
    }
}

struct LabelsSheet: View {
    @ObservedObject var controller: EditorController
    @EnvironmentObject var library: Library
    @Environment(\.dismiss) private var dismiss
    let initialText: String
    @State private var text = ""
    @State private var layout = 0
    @State private var perRecipient = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Label text") {
                    TextField("Name and address", text: $text, axis: .vertical).lineLimit(3...6)
                    if !controller.mergeFields.isEmpty {
                        Toggle("One label per recipient (\(controller.mergeRecords.count))", isOn: $perRecipient)
                        Menu("Insert field") {
                            ForEach(controller.mergeFields, id: \.self) { f in Button(f) { text += MailMerge.marker(f) } }
                        }
                    }
                }
                Picker("Labels", selection: $layout) {
                    ForEach(Mailings.LabelLayout.all.indices, id: \.self) { i in Text(Mailings.LabelLayout.all[i].name).tag(i) }
                }
            }
            .navigationTitle("Labels")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") {
                        var texts = [text]
                        if perRecipient {
                            texts = controller.mergeRecords.map { rec in
                                var t = text
                                for (k, v) in rec { t = t.replacingOccurrences(of: MailMerge.marker(k), with: v) }
                                return t
                            }
                        }
                        library.add(Mailings.labels(texts, layout: Mailings.LabelLayout.all[layout]), name: "Labels")
                        dismiss()
                    }
                    .disabled(text.isEmpty)
                }
            }
            .onAppear { text = initialText }
        }
    }
}

// MARK: - Drawing (Pen, Eraser, Ink to Text)

struct DrawingSheet: View {
    enum Mode: String, Identifiable { case pen, eraser, inkToText; var id: String { rawValue } }
    let mode: Mode
    let controller: EditorController
    @Environment(\.dismiss) private var dismiss
    @State private var canvas = PKCanvasView()
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            CanvasView(canvas: canvas, mode: mode)
                .background(Color.white)
                .overlay(alignment: .bottom) {
                    if let problem { Text(problem).padding(8).background(.thinMaterial, in: Capsule()).padding() }
                }
                .navigationTitle(mode == .inkToText ? "Write, then Convert" : "Draw")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(mode == .inkToText ? "Convert" : "Insert") { finish() }
                    }
                }
        }
    }

    private func image() -> UIImage? {
        let d = canvas.drawing
        guard !d.bounds.isEmpty else { return nil }
        var img: UIImage?
        // Ink is drawn dark on a white page whatever the system appearance.
        UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
            img = d.image(from: d.bounds.insetBy(dx: -12, dy: -12), scale: 2)
        }
        return img
    }

    private func finish() {
        guard let img = image() else { dismiss(); return }
        if mode != .inkToText {
            controller.insertImage(img)
            dismiss()
            return
        }
        // Handwriting recognition on the drawing.
        let flat = UIGraphicsImageRenderer(size: img.size).image { ctx in
            UIColor.white.setFill(); ctx.fill(CGRect(origin: .zero, size: img.size))
            img.draw(at: .zero)
        }
        guard let cg = flat.cgImage else { return }
        let request = VNRecognizeTextRequest { req, _ in
            let lines = (req.results as? [VNRecognizedTextObservation] ?? [])
                .sorted { $0.boundingBox.minY > $1.boundingBox.minY }
                .compactMap { $0.topCandidates(1).first?.string }
            DispatchQueue.main.async {
                if lines.isEmpty { problem = "No handwriting recognised. Try writing larger." ; return }
                controller.insert(lines.joined(separator: "\n"))
                dismiss()
            }
        }
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        DispatchQueue.global(qos: .userInitiated).async {
            try? VNImageRequestHandler(cgImage: cg).perform([request])
        }
    }
}

private struct CanvasView: UIViewRepresentable {
    let canvas: PKCanvasView
    let mode: DrawingSheet.Mode

    func makeCoordinator() -> PKToolPicker { PKToolPicker() }

    func makeUIView(context: Context) -> PKCanvasView {
        canvas.drawingPolicy = .anyInput
        canvas.backgroundColor = .white
        canvas.overrideUserInterfaceStyle = .light
        let tool: PKTool = mode == .eraser ? PKEraserTool(.vector) as PKTool : PKInkingTool(.pen, color: .black, width: mode == .inkToText ? 4 : 3)
        canvas.tool = tool
        let picker = context.coordinator
        picker.selectedTool = canvas.tool
        picker.addObserver(canvas)
        DispatchQueue.main.async {
            picker.setVisible(true, forFirstResponder: canvas)
            canvas.becomeFirstResponder()
        }
        return canvas
    }

    func updateUIView(_ uiView: PKCanvasView, context: Context) {}
}

// MARK: - Shapes

enum ShapeKind: String, CaseIterable, Identifiable {
    case rectangle = "Rectangle", rounded = "Rounded Rectangle", oval = "Oval", triangle = "Triangle"
    case arrow = "Arrow", star = "Star", line = "Line"
    var id: String { rawValue }

    func image(color: UIColor = UIColor(red: 0, green: 0.588, blue: 0.533, alpha: 1)) -> UIImage {
        let size = CGSize(width: 240, height: 150)
        let r = CGRect(origin: .zero, size: size).insetBy(dx: 6, dy: 6)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            let p: UIBezierPath
            switch self {
            case .rectangle: p = UIBezierPath(rect: r)
            case .rounded: p = UIBezierPath(roundedRect: r, cornerRadius: 22)
            case .oval: p = UIBezierPath(ovalIn: r)
            case .triangle:
                p = UIBezierPath()
                p.move(to: CGPoint(x: r.midX, y: r.minY)); p.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
                p.addLine(to: CGPoint(x: r.minX, y: r.maxY)); p.close()
            case .arrow:
                p = UIBezierPath()
                let y1 = r.minY + r.height * 0.3, y2 = r.minY + r.height * 0.7, x = r.maxX - r.width * 0.3
                p.move(to: CGPoint(x: r.minX, y: y1)); p.addLine(to: CGPoint(x: x, y: y1)); p.addLine(to: CGPoint(x: x, y: r.minY))
                p.addLine(to: CGPoint(x: r.maxX, y: r.midY)); p.addLine(to: CGPoint(x: x, y: r.maxY)); p.addLine(to: CGPoint(x: x, y: y2))
                p.addLine(to: CGPoint(x: r.minX, y: y2)); p.close()
            case .star:
                p = UIBezierPath()
                let c = CGPoint(x: r.midX, y: r.midY), outer = min(r.width, r.height) / 2, inner = outer * 0.45
                for i in 0..<10 {
                    let a = CGFloat(i) * .pi / 5 - .pi / 2
                    let rad = i.isMultiple(of: 2) ? outer : inner
                    let pt = CGPoint(x: c.x + cos(a) * rad, y: c.y + sin(a) * rad)
                    if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
                }
                p.close()
            case .line:
                p = UIBezierPath()
                p.move(to: CGPoint(x: r.minX, y: r.midY)); p.addLine(to: CGPoint(x: r.maxX, y: r.midY))
            }
            if self != .line { color.withAlphaComponent(0.2).setFill(); p.fill() }
            color.setStroke()
            p.lineWidth = 4
            p.lineJoinStyle = .round
            p.stroke()
        }
    }
}

// MARK: - File picker that copies the chosen files

/// Lets the user pick any file; iOS makes a private copy for the app, so no
/// permission to the original location is needed afterwards.
struct DocumentPicker: UIViewControllerRepresentable {
    let types: [UTType]
    var multiple = false
    let onPick: ([URL]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPick) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let vc = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        vc.allowsMultipleSelection = multiple
        vc.delegate = context.coordinator
        return vc
    }

    func updateUIViewController(_ vc: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: ([URL]) -> Void
        init(_ f: @escaping ([URL]) -> Void) { onPick = f }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { onPick(urls) }
    }
}
