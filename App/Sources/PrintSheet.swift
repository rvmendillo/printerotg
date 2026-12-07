import Network
import SwiftUI
import UIKit
import WordCore

enum PrintTarget: Hashable {
    case airPrint                       // any AirPrint printer, plus Mac/PC-shared printers
    case usb                            // M-series iPad + USB-C adapter, via the DriverKit extension
    case raw(host: String, port: UInt16) // JetDirect port 9100 (generic network printers, print servers)
    case ipp(url: String)               // IPP printers not advertised over Bonjour
}

enum DriverLanguage: String, CaseIterable, Identifiable {
    case escp2 = "Epson ESC/P2"
    case pcl = "PCL (generic)"
    var id: String { rawValue }
    var encoder: PrinterLanguage { self == .escp2 ? EscP2() : PCL() }
}

struct PrintSheet: View {
    let document: WordDocument
    @Environment(\.dismiss) private var dismiss
    @State private var target = 0
    @State private var language = DriverLanguage.escp2
    @State private var dpi = 360
    @State private var host = ""
    @State private var ippURL = "ipp://"
    @State private var status = ""
    @State private var busy = false
    @StateObject private var discovery = PrinterDiscovery()
    @State private var found: DiscoveredPrinter?

    var body: some View {
        NavigationStack {
            Form {
                Picker("Printer", selection: $target) {
                    Text("AirPrint / shared printer").tag(0)
                    Text("USB (OTG cable, iPad M1+)").tag(1)
                    Text("Network raw (port 9100)").tag(2)
                    Text("Network IPP").tag(3)
                    Text("Shared USB printer (Bridge)").tag(4)
                }
                if target == 4 {
                    if discovery.printers.isEmpty {
                        Text("Looking for printers… Run PrinterOTG Bridge on the computer the USB printer is plugged into, on the same Wi-Fi.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    ForEach(discovery.printers) { p in
                        Button {
                            found = p
                            if let l = p.language { language = l }
                        } label: {
                            HStack {
                                Text(p.name)
                                Spacer()
                                if found == p { Image(systemName: "checkmark") }
                            }
                        }
                    }
                }
                if target == 1 || target == 2 || target == 4 {
                    Picker("Printer language", selection: $language) {
                        ForEach(DriverLanguage.allCases) { Text($0.rawValue).tag($0) }
                    }
                    Picker("Resolution", selection: $dpi) {
                        Text("180 dpi (dot matrix, draft)").tag(180)
                        Text("300 dpi").tag(300)
                        Text("360 dpi").tag(360)
                    }
                }
                if target == 1 {
                    Text(USBPrinterClient.availabilityText).font(.footnote).foregroundStyle(.secondary)
                }
                if target == 2 { TextField("Printer IP address", text: $host).keyboardType(.numbersAndPunctuation) }
                if target == 3 { TextField("ipp://host/ipp/print", text: $ippURL).keyboardType(.URL) }
                if !status.isEmpty { Text(status) }
            }
            .navigationTitle("Print")
            .onAppear { discovery.start() }
            .onDisappear { discovery.stop() }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Print") { Task { await run() } }.disabled(busy) }
            }
        }
    }

    @MainActor
    private func run() async {
        busy = true
        defer { busy = false }
        do {
            switch target {
            case 0:
                let c = UIPrintInteractionController.shared
                let info = UIPrintInfo.printInfo()
                info.jobName = document.title ?? "Document"
                info.outputType = .general
                c.printInfo = info
                c.printingItem = PageRenderer.pdf(document)
                c.present(animated: true)
                return
            case 1:
                status = "Rendering…"
                let bytes = language.encoder.encode(pages: PageRenderer.bitmaps(document, dpi: dpi))
                status = "Sending \(bytes.count / 1024) KB over USB…"
                try await Task.detached { try USBPrinterClient().send(bytes) }.value
            case 2:
                status = "Rendering…"
                let bytes = language.encoder.encode(pages: PageRenderer.bitmaps(document, dpi: dpi))
                guard !host.isEmpty else { throw PrintError.badAddress }
                try await RawSocket.send(bytes, to: .hostPort(host: NWEndpoint.Host(host), port: 9100))
            case 4:
                guard let p = found else { throw PrintError.noPrinterChosen }
                status = "Rendering…"
                let bytes = language.encoder.encode(pages: PageRenderer.bitmaps(document, dpi: dpi))
                status = "Sending \(bytes.count / 1024) KB to \(p.name)…"
                try await RawSocket.send(bytes, to: p.endpoint)
            default:
                guard let url = URL(string: ippURL.replacingOccurrences(of: "ipp://", with: "http://")
                    .replacingOccurrences(of: "ipps://", with: "https://")), url.host != nil
                else { throw PrintError.badAddress }
                var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)!
                if comps.port == nil { comps.port = url.scheme == "https" ? 443 : 631 }
                var req = URLRequest(url: comps.url!)
                req.httpMethod = "POST"
                req.setValue("application/ipp", forHTTPHeaderField: "Content-Type")
                req.httpBody = Data(IPP.printJob(printerURI: ippURL, jobName: document.title ?? "Document",
                                                 mimeType: "application/pdf", document: [UInt8](PageRenderer.pdf(document))))
                let (data, _) = try await URLSession.shared.data(for: req)
                // Status code is bytes 2–3 of the response; 0x0000–0x00FF is success.
                guard data.count >= 4, data[2] == 0 else { throw PrintError.ippStatus(data.count >= 4 ? Int(data[2]) << 8 | Int(data[3]) : -1) }
            }
            status = "Sent to printer."
        } catch {
            status = error.localizedDescription
        }
    }
}

enum PrintError: LocalizedError {
    case badAddress, noPrinterChosen, ippStatus(Int), connection(String)
    var errorDescription: String? {
        switch self {
        case .badAddress: return "Enter a valid printer address."
        case .noPrinterChosen: return "Choose a printer from the list."
        case .ippStatus(let s): return String(format: "Printer refused the job (IPP status 0x%04X).", s)
        case .connection(let m): return "Could not reach printer: \(m)"
        }
    }
}

/// Raw TCP printing, as used by JetDirect-compatible printers and cheap
/// USB-to-network print servers that make old USB-only printers networked.
enum RawSocket {
    static func send(_ bytes: [UInt8], to endpoint: NWEndpoint) async throws {
        let conn = NWConnection(to: endpoint, using: .tcp)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            var finished = false
            func finish(_ e: Error?) {
                guard !finished else { return }
                finished = true
                conn.cancel()
                if let e { cont.resume(throwing: e) } else { cont.resume() }
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    conn.send(content: Data(bytes), contentContext: .finalMessage, isComplete: true,
                              completion: .contentProcessed { finish($0) })
                case .failed(let e), .waiting(let e): finish(PrintError.connection(e.localizedDescription))
                default: break
                }
            }
            conn.start(queue: .global())
        }
    }
}
