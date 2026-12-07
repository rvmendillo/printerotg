import SwiftUI
import UIKit
import WordCore

/// Shared handle so SwiftUI toolbar buttons can act on the UITextView.
@MainActor
final class EditorController: ObservableObject {
    weak var textView: UITextView?
    @Published var wordCount = 0

    func toggle(_ trait: UIFontDescriptor.SymbolicTraits) {
        mutateFont { f in
            var t = f.fontDescriptor.symbolicTraits
            if t.contains(trait) { t.remove(trait) } else { t.insert(trait) }
            return f.fontDescriptor.withSymbolicTraits(t).map { UIFont(descriptor: $0, size: f.pointSize) } ?? f
        }
    }

    func setSize(_ size: CGFloat) { mutateFont { $0.withSize(size) } }

    func toggleAttribute(_ key: NSAttributedString.Key) {
        guard let tv = textView, tv.selectedRange.length > 0 else { return }
        let on = (tv.textStorage.attribute(key, at: tv.selectedRange.location, effectiveRange: nil) as? Int ?? 0) != 0
        apply { $0.addAttribute(key, value: on ? 0 : NSUnderlineStyle.single.rawValue, range: $1) }
    }

    func align(_ a: NSTextAlignment) {
        guard let tv = textView else { return }
        let r = (tv.text as NSString).paragraphRange(for: tv.selectedRange)
        apply(range: r) { s, r in
            s.enumerateAttribute(.paragraphStyle, in: r) { v, sub, _ in
                let ps = ((v as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
                ps.alignment = a
                s.addAttribute(.paragraphStyle, value: ps, range: sub)
            }
        }
    }

    func setStyle(_ id: String?) {
        guard let tv = textView else { return }
        let r = (tv.text as NSString).paragraphRange(for: tv.selectedRange)
        apply(range: r) { s, r in
            if let id { s.addAttribute(AttributedConverter.styleKey, value: id, range: r) }
            else { s.removeAttribute(AttributedConverter.styleKey, range: r) }
            s.addAttribute(.font, value: AttributedConverter.font(for: Run(text: ""), style: id), range: r)
        }
    }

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
        tv.delegate?.textViewDidChange?(tv)
        return count
    }

    private func mutateFont(_ f: @escaping (UIFont) -> UIFont) {
        apply { s, r in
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
        tv.delegate?.textViewDidChange?(tv)
    }
}

struct EditorScreen: View {
    @Binding var file: WordFile
    @StateObject private var controller = EditorController()
    @State private var showFind = false
    @State private var showPrint = false
    @State private var find = ""
    @State private var replace = ""

    var body: some View {
        RichTextView(file: $file, controller: controller)
            .toolbar {
                ToolbarItemGroup(placement: .secondaryAction) {
                    Button("Normal") { controller.setStyle(nil) }
                    Button("Title") { controller.setStyle("Title") }
                    Button("Heading 1") { controller.setStyle("Heading1") }
                    Button("Heading 2") { controller.setStyle("Heading2") }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    Button { showFind = true } label: { Image(systemName: "magnifyingglass") }
                    Button { showPrint = true } label: { Image(systemName: "printer") }
                }
                ToolbarItem(placement: .bottomBar) { Text("\(controller.wordCount) words").font(.footnote) }
            }
            .alert("Find and Replace", isPresented: $showFind) {
                TextField("Find", text: $find)
                TextField("Replace with", text: $replace)
                Button("Replace All") { _ = controller.findAndReplace(find, replace) }
                Button("Cancel", role: .cancel) {}
            }
            .sheet(isPresented: $showPrint) { PrintSheet(document: file.document) }
            .onAppear { Diagnostics.log("editor shown blocks=\(file.document.blocks.count)") }
    }
}

struct RichTextView: UIViewRepresentable {
    @Binding var file: WordFile
    let controller: EditorController

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.attributedText = AttributedConverter.attributed(from: file.document)
        tv.delegate = context.coordinator
        tv.allowsEditingTextAttributes = true
        tv.textContainerInset = UIEdgeInsets(top: 24, left: 20, bottom: 24, right: 20)
        controller.textView = tv
        tv.inputAccessoryView = FormatBar.make(controller)
        controller.wordCount = Self.words(tv.text)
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
            parent.file.document = AttributedConverter.document(from: tv.attributedText, keeping: parent.file.document)
            Task { @MainActor in parent.controller.wordCount = RichTextView.words(tv.text) }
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
        let sizes = UIMenu(title: "Font Size", children: [8, 10, 11, 12, 14, 18, 24, 36].map { s in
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
