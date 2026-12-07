import SwiftUI
import UniformTypeIdentifiers
import WordCore

/// The app's own document folder. Every document is a local copy here, so
/// opening never depends on another app's file permissions. The folder is
/// visible in the Files app as On My iPhone > PrinterOTG Writer.
@MainActor
final class Library: ObservableObject {
    struct Item: Identifiable, Hashable {
        let url: URL
        let modified: Date
        var id: URL { url }
        var name: String { url.deletingPathExtension().lastPathComponent }
        var ext: String { url.pathExtension.uppercased() }
    }

    @Published private(set) var items: [Item] = []
    @Published var open: Item?
    @Published var error: String?

    static var folder: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    private static let extensions: Set<String> = ["docx", "dotx", "docm", "dotm", "doc", "rtf", "txt"]

    init() {
        refresh()
        // UI tests pass files as UITEST_IMPORT_n = "name|base64" to exercise importing.
        let env = ProcessInfo.processInfo.environment
        for key in env.keys.sorted() where key.hasPrefix("UITEST_IMPORT_") {
            guard let v = env[key], let bar = v.firstIndex(of: "|"),
                  let data = Data(base64Encoded: String(v[v.index(after: bar)...])) else { continue }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(String(v[..<bar]))
            try? data.write(to: url)
            importCopy(of: url, openAfter: false)
        }
    }

    func refresh() {
        let fm = FileManager.default
        let urls = (try? fm.contentsOfDirectory(at: Self.folder, includingPropertiesForKeys: [.contentModificationDateKey],
                                                options: [.skipsHiddenFiles])) ?? []
        items = urls
            .filter { Self.extensions.contains($0.pathExtension.lowercased()) && $0.lastPathComponent != Diagnostics.fileName }
            .map { Item(url: $0, modified: (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
            .sorted { $0.modified > $1.modified }
    }

    /// A file name in the library that does not clash with an existing one.
    private func freeURL(_ base: String, _ ext: String) -> URL {
        var url = Self.folder.appendingPathComponent(base).appendingPathExtension(ext)
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = Self.folder.appendingPathComponent("\(base) \(n)").appendingPathExtension(ext)
            n += 1
        }
        return url
    }

    @discardableResult
    func newDocument() -> Item? {
        let url = freeURL("Document", "docx")
        do {
            try DocxWriter.write(WordDocument(blocks: [.paragraph(Paragraph())])).write(to: url)
            Diagnostics.log("new document \(url.lastPathComponent)")
            refresh()
            let item = items.first { $0.url == url }
            open = item
            return item
        } catch {
            fail("Could not create a document", error)
            return nil
        }
    }

    /// Copies a file from Files, iCloud, another app or an "Open in" share
    /// into the library. The format is checked from the content; Word 97–2003
    /// and Word 2003 XML files are converted to .docx on the way in.
    func importCopy(of source: URL, openAfter: Bool) {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        Diagnostics.log("import \(source.lastPathComponent) scoped=\(scoped)")
        var data: Data?
        var readError: Error?
        var coordError: NSError?
        // Coordinated read also downloads iCloud files that are not on the device yet.
        NSFileCoordinator().coordinate(readingItemAt: source, options: .withoutChanges, error: &coordError) { url in
            do { data = try Data(contentsOf: url) } catch { readError = error }
        }
        if data == nil, coordError != nil || readError != nil { data = try? Data(contentsOf: source) }
        guard let data else {
            fail("Could not read \(source.lastPathComponent)", coordError ?? readError ?? CocoaError(.fileReadUnknown))
            return
        }
        let name = source.deletingPathExtension().lastPathComponent
        var ext = source.pathExtension.lowercased()
        var bytes = data
        let kind = DocumentIO.kind(of: data)
        Diagnostics.log("import kind=\(kind) size=\(data.count)")
        do {
            switch kind {
            case .docx:
                if !["docx", "docm", "dotx", "dotm"].contains(ext) { ext = "docx" }
                _ = try DocxReader.read(data)   // fail now, not when opening
            case .rtf: ext = "rtf"
            case .text: if ext != "txt" { ext = "txt" }
            case .legacyDoc, .wordXML:
                bytes = DocxWriter.write(try DocumentIO.load(data).0)
                ext = "docx"
            case .pdf, .unknown:
                _ = try DocumentIO.load(data)
            }
        } catch {
            fail("Could not open \(source.lastPathComponent)", error)
            return
        }
        let target = freeURL(name, ext)
        do {
            try bytes.write(to: target, options: .atomic)
        } catch {
            fail("Could not save \(source.lastPathComponent)", error)
            return
        }
        Diagnostics.log("imported \(source.lastPathComponent) -> \(target.lastPathComponent)")
        if source.path.contains("/Inbox/") || source.path.contains("/tmp/") { try? FileManager.default.removeItem(at: source) }
        refresh()
        if openAfter { openSoon(target) }
    }

    /// Opens a document once any picker sheet has finished closing; a push
    /// started during the sheet's dismissal can be dropped by SwiftUI.
    private func openSoon(_ url: URL) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self else { return }
            self.refresh()
            if let item = self.items.first(where: { $0.url == url }) {
                self.open = item
                Diagnostics.log("opening \(url.lastPathComponent)")
            }
        }
    }

    /// Saves a generated document (mail merge, envelope, labels, compare) and opens it.
    func add(_ doc: WordDocument, name: String) {
        let url = freeURL(name, "docx")
        do {
            try DocxWriter.write(doc).write(to: url, options: .atomic)
            refresh()
            open = nil
            openSoon(url)
        } catch {
            fail("Could not create \(name)", error)
        }
    }

    func delete(_ item: Item) {
        try? FileManager.default.removeItem(at: item.url)
        refresh()
    }

    func rename(_ item: Item, to name: String) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "/", with: "-")
        guard !clean.isEmpty, clean != item.name else { return }
        let target = freeURL(clean, item.url.pathExtension)
        do { try FileManager.default.moveItem(at: item.url, to: target) } catch { fail("Could not rename", error) }
        refresh()
    }

    func duplicate(_ item: Item) {
        let target = freeURL(item.name + " copy", item.url.pathExtension)
        try? FileManager.default.copyItem(at: item.url, to: target)
        refresh()
    }

    private func fail(_ what: String, _ e: Error) {
        Diagnostics.log("\(what): \(e)")
        error = "\(what): \(e.localizedDescription)"
    }
}

struct LibraryView: View {
    @EnvironmentObject var library: Library
    @State private var importing = false
    @State private var renaming: Library.Item?
    @State private var newName = ""

    var body: some View {
        NavigationStack {
            List {
                if library.items.isEmpty {
                    ContentUnavailableView {
                        Label("No documents", systemImage: "doc.text")
                    } description: {
                        Text("Tap New to start writing, or Import to copy a Word file into the app. You can also share a file to PrinterOTG Writer from Files, Mail, WPS Office or OfficeSuite.")
                    } actions: {
                        Button("Import a Document") { importing = true }.buttonStyle(.borderedProminent)
                    }
                }
                ForEach(library.items) { item in
                    Button { library.open = item } label: {
                        HStack(spacing: 14) {
                            Image(systemName: "doc.text.fill").font(.title2).foregroundStyle(.tint)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.name).foregroundStyle(.primary)
                                Text("\(item.ext) · \(item.modified.formatted(date: .abbreviated, time: .shortened))")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .accessibilityIdentifier("doc-\(item.name)")
                    .contextMenu {
                        Button("Rename", systemImage: "pencil") { newName = item.name; renaming = item }
                        Button("Duplicate", systemImage: "plus.square.on.square") { library.duplicate(item) }
                        ShareLink(item: item.url)
                        Button("Delete", systemImage: "trash", role: .destructive) { library.delete(item) }
                    }
                    .swipeActions {
                        Button("Delete", systemImage: "trash", role: .destructive) { library.delete(item) }
                    }
                }
            }
            .navigationTitle("PrinterOTG Writer")
            .toolbar {
                ToolbarItemGroup(placement: .bottomBar) {
                    Button { importing = true } label: { Label("Import", systemImage: "square.and.arrow.down") }
                        .labelStyle(.titleAndIcon)
                        .accessibilityIdentifier("Import")
                    Spacer()
                    Button { library.newDocument() } label: { Label("New", systemImage: "square.and.pencil") }
                        .labelStyle(.titleAndIcon)
                        .accessibilityIdentifier("New Document")
                }
            }
            .refreshable { library.refresh() }
            .navigationDestination(item: $library.open) { item in
                EditorScreen(url: item.url).onDisappear { library.refresh() }
            }
            // iOS copies the picked files for the app; they are then moved into
            // the library and opened from there. Every file can be picked: the
            // content, not the name, decides whether it opens.
            .sheet(isPresented: $importing) {
                DocumentPicker(types: UTType.anyFile, multiple: true) { urls in
                    for u in urls { library.importCopy(of: u, openAfter: urls.count == 1) }
                }
                .ignoresSafeArea()
            }
            .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("Name", text: $newName)
                Button("Rename") { if let r = renaming { library.rename(r, to: newName) } }
                Button("Cancel", role: .cancel) {}
            }
            .alert("Problem", isPresented: Binding(get: { library.error != nil }, set: { if !$0 { library.error = nil } })) {
                Button("OK") {}
            } message: { Text(library.error ?? "") }
            .onAppear { library.refresh() }
        }
    }
}
