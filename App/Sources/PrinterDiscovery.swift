import Foundation
import Network

/// A raw-printing printer found on the local network: the PrinterOTG Bridge
/// sharing a USB printer, a JetDirect printer, or a USB print server box.
/// IPP/AirPrint printers are not listed here: the system AirPrint picker
/// already shows them.
struct DiscoveredPrinter: Identifiable, Hashable {
    let id: String
    let name: String
    let endpoint: NWEndpoint
    /// Language the bridge reported, if it is a PrinterOTG Bridge.
    let language: DriverLanguage?
}

@MainActor
final class PrinterDiscovery: ObservableObject {
    @Published private(set) var printers: [DiscoveredPrinter] = []
    private var browser: NWBrowser?

    func start() {
        guard browser == nil else { return }
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: "_pdl-datastream._tcp", domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            let found = results.compactMap(Self.printer(from:)).sorted { $0.name < $1.name }
            Task { @MainActor in self?.printers = found }
        }
        b.start(queue: .main)
        browser = b
    }

    func stop() {
        browser?.cancel()
        browser = nil
    }

    nonisolated static func printer(from r: NWBrowser.Result) -> DiscoveredPrinter? {
        guard case let .service(name, _, _, _) = r.endpoint else { return nil }
        var language: DriverLanguage?
        if case let .bonjour(txt) = r.metadata {
            switch txt["printotg"] ?? "" {
            case "escp2": language = .escp2
            case "pcl": language = .pcl
            default:
                let pdl = txt["pdl"] ?? ""
                if pdl.contains("escp") { language = .escp2 } else if pdl.contains("PCL") { language = .pcl }
            }
        }
        return DiscoveredPrinter(id: "\(r.endpoint)", name: name, endpoint: r.endpoint, language: language)
    }
}
