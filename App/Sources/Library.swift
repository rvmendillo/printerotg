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

    private static let extensions: Set<String> = ["docx", "dotx", "docm", "doc", "rtf", "txt"]

    init() { refresh() }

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
    /// into the library. Security-scoped access is held only while copying.
    func importCopy(of source: URL, openAfter: Bool) {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let ext = source.pathExtension.isEmpty ? "docx" : source.pathExtension.lowercased()
        // Files already in our folder (e.g. Inbox copies) are moved, not duplicated.
        let target = freeURL(source.deletingPathExtension().lastPathComponent, ext)
        var coordError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: source, options: .withoutChanges, error: &coordError) { readURL in
            do { try FileManager.default.copyItem(at: readURL, to: target) } catch { copyError = error }
        }
        if let e = coordError ?? copyError {
            fail("Could not import \(source.lastPathComponent)", e)
            return
        }
        Diagnostics.log("imported \(source.lastPathComponent) -> \(target.lastPathComponent)")
        if source.path.contains("/Inbox/") { try? FileManager.default.removeItem(at: source) }
        refresh()
        if openAfter { open = items.first { $0.url == target } }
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
                    ContentUnavailableView("No documents", systemImage: "doc.text",
                                           description: Text("Tap New to start writing, or Import to copy a Word file into the app."))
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
            // The picked files are copied into the library, then opened from there.
            .fileImporter(isPresented: $importing, allowedContentTypes: UTType.openable, allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls):
                    for u in urls { library.importCopy(of: u, openAfter: urls.count == 1) }
                case .failure(let e):
                    library.error = e.localizedDescription
                }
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
