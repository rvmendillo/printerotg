import Network
import SwiftUI
import UIKit
import WordCore

enum DriverLanguage: String, CaseIterable, Identifiable, Codable {
    case escp2 = "Epson ESC/P2"
    case pcl = "PCL (generic)"
    var id: String { rawValue }
    var encoder: PrinterLanguage { self == .escp2 ? EscP2() : PCL() }
}

struct PrintSheet: View {
    let document: WordDocument
    @Environment(\.dismiss) private var dismiss
    @StateObject private var store = PrinterStore()
    @State private var selection: UUID?
    @State private var useAirPrint = false
    @State private var ippURL = "ipp://"
    @State private var useIPP = false
    @State private var status = ""
    @State private var busy = false

    var body: some View {
        NavigationStack {
            Form {
                Section("USB printer via print server") {
                    ForEach(store.printers) { p in
                        Button {
                            selection = p.id; useAirPrint = false; useIPP = false
                        } label: {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(p.name)
                                    Text("\(p.host) · \(p.language.rawValue)").font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if selection == p.id && !useAirPrint && !useIPP { Image(systemName: "checkmark") }
                            }
                        }
                    }
                    .onDelete { store.printers.remove(atOffsets: $0) }
                    NavigationLink("Add Print Server…") { PrintServerSetupView(store: store) }
                }
                Section("Other printers") {
                    Button {
                        useAirPrint = true; useIPP = false
                    } label: {
                        HStack { Text("AirPrint printer"); Spacer(); if useAirPrint { Image(systemName: "checkmark") } }
                    }
                    Button {
                        useIPP = true; useAirPrint = false
                    } label: {
                        HStack { Text("IPP printer by address"); Spacer(); if useIPP { Image(systemName: "checkmark") } }
                    }
                    if useIPP { TextField("ipp://host/ipp/print", text: $ippURL).keyboardType(.URL).textInputAutocapitalization(.never) }
                }
                if !status.isEmpty { Text(status) }
            }
            .navigationTitle("Print")
            .onAppear { if selection == nil { selection = store.defaultPrinter?.id } }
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
            if useAirPrint {
                let c = UIPrintInteractionController.shared
                let info = UIPrintInfo.printInfo()
                info.jobName = document.title ?? "Document"
                info.outputType = .general
                c.printInfo = info
                c.printingItem = PageRenderer.pdf(document)
                c.present(animated: true)
                return
            }
            if useIPP {
                try await sendIPP()
            } else {
                guard let p = store.printers.first(where: { $0.id == selection }) else { throw PrintError.noPrinterChosen }
                status = "Rendering…"
                let bytes = p.language.encoder.encode(pages: PageRenderer.bitmaps(document, dpi: p.dpi))
                status = "Sending \(bytes.count / 1024) KB to \(p.name)…"
                try await RawSocket.send(bytes, to: p.endpoint)
                store.defaultId = p.id
            }
            status = "Sent to printer."
        } catch {
            status = error.localizedDescription
        }
    }

    private func sendIPP() async throws {
        guard let url = URL(string: ippURL.replacingOccurrences(of: "ipp://", with: "http://")
            .replacingOccurrences(of: "ipps://", with: "https://")), url.host != nil,
            var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { throw PrintError.badAddress }
        if comps.port == nil { comps.port = url.scheme == "https" ? 443 : 631 }
        guard let target = comps.url else { throw PrintError.badAddress }
        var req = URLRequest(url: target)
        req.httpMethod = "POST"
        req.setValue("application/ipp", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data(IPP.printJob(printerURI: ippURL, jobName: document.title ?? "Document",
                                         mimeType: "application/pdf", document: [UInt8](PageRenderer.pdf(document))))
        let (data, _) = try await URLSession.shared.data(for: req)
        // Status code is bytes 2–3 of the response; 0x0000–0x00FF is success.
        guard data.count >= 4, data[data.startIndex + 2] == 0 else {
            let code = data.count >= 4 ? Int(data[data.startIndex + 2]) << 8 | Int(data[data.startIndex + 3]) : -1
            throw PrintError.ippStatus(code)
        }
    }
}

enum PrintError: LocalizedError {
    case badAddress, noPrinterChosen, ippStatus(Int), connection(String)
    var errorDescription: String? {
        switch self {
        case .badAddress: return "Enter a valid printer address."
        case .noPrinterChosen: return "Choose a printer, or add a print server."
        case .ippStatus(let s): return String(format: "Printer refused the job (IPP status 0x%04X).", s)
        case .connection(let m): return "Could not reach printer: \(m)"
        }
    }
}

/// Raw TCP printing (port 9100), used by USB print server boxes, JetDirect
/// printers and the PrinterOTG Bridge.
enum RawSocket {
    static func send(_ bytes: [UInt8], to endpoint: NWEndpoint) async throws {
        let conn = NWConnection(to: endpoint, using: .tcp)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let lock = NSLock()
            var finished = false
            func finish(_ e: Error?) {
                lock.lock(); defer { lock.unlock() }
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
