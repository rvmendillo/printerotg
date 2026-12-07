import Foundation
import OSLog
import UIKit

/// Writes a plain-text diagnostics log the user can share from the Files app
/// (On My iPhone > PrinterOTG Writer > PrinterOTG-Diagnostics.txt).
/// Keeps the last ~200 KB. Also mirrors each line to the unified log.
enum Diagnostics {
    private static let logger = Logger(subsystem: "printotg", category: "documents")
    private static let queue = DispatchQueue(label: "printotg.diagnostics")
    static let fileName = "PrinterOTG-Diagnostics.txt"

    static var url: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent(fileName)
    }

    static func log(_ message: String) {
        logger.notice("\(message, privacy: .public)")
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
        queue.async {
            guard let url else { return }
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile()
                h.write(Data(line.utf8))
                if h.offsetInFile > 200_000 { trim(url) }
                try? h.close()
            } else {
                try? Data(line.utf8).write(to: url)
            }
        }
    }

    private static func trim(_ url: URL) {
        guard let d = try? Data(contentsOf: url) else { return }
        try? d.suffix(100_000).write(to: url)
    }

    static func launchReport() -> String {
        let b = Bundle.main
        let types = (b.object(forInfoDictionaryKey: "CFBundleDocumentTypes") as? [[String: Any]])?
            .flatMap { $0["LSItemContentTypes"] as? [String] ?? [] } ?? []
        return [
            "launch app=\(b.bundleIdentifier ?? "?") version=\(b.object(forInfoDictionaryKey: "CFBundleShortVersionString") ?? "?")(\(b.object(forInfoDictionaryKey: "CFBundleVersion") ?? "?"))",
            "device=\(UIDevice.current.model) ios=\(UIDevice.current.systemVersion)",
            "browser=\(b.object(forInfoDictionaryKey: "UISupportsDocumentBrowser") ?? "missing") inPlace=\(b.object(forInfoDictionaryKey: "LSSupportsOpeningDocumentsInPlace") ?? "missing")",
            "documentTypes=\(types.joined(separator: ","))",
        ].joined(separator: " | ")
    }
}
