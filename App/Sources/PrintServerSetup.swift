import Foundation
import Network
import SwiftUI
import WordCore

/// A print server (or raw network printer) the user has set up.
struct SavedPrinter: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var host: String
    var port: UInt16 = 9100
    var language: DriverLanguage
    var dpi: Int

    var endpoint: NWEndpoint {
        .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? 9100)
    }
}

@MainActor
final class PrinterStore: ObservableObject {
    @Published var printers: [SavedPrinter] = [] { didSet { save() } }
    @Published var defaultId: UUID? { didSet { UserDefaults.standard.set(defaultId?.uuidString, forKey: "defaultPrinter") } }
    private let key = "savedPrinters"

    init() {
        if let d = UserDefaults.standard.data(forKey: key),
           let p = try? JSONDecoder().decode([SavedPrinter].self, from: d) { printers = p }
        defaultId = UserDefaults.standard.string(forKey: "defaultPrinter").flatMap(UUID.init)
    }

    var defaultPrinter: SavedPrinter? { printers.first { $0.id == defaultId } ?? printers.first }

    private func save() {
        if let d = try? JSONEncoder().encode(printers) { UserDefaults.standard.set(d, forKey: key) }
    }
}

/// Finds print servers that do not announce themselves over Bonjour (many
/// cheap USB print server boxes don't) by trying TCP port 9100 on every
/// address of the phone's Wi-Fi subnet.
enum SubnetScanner {
    /// The phone's Wi-Fi IPv4 address and netmask, from en0.
    static func wifiAddress() -> (ip: UInt32, mask: UInt32)? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let i = p.pointee
            guard String(cString: i.ifa_name) == "en0", let a = i.ifa_addr, a.pointee.sa_family == UInt8(AF_INET),
                  let m = i.ifa_netmask else { continue }
            let ip = a.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            let mask = m.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            return (ip, mask)
        }
        return nil
    }

    static func dotted(_ v: UInt32) -> String {
        "\(v >> 24).\((v >> 16) & 0xFF).\((v >> 8) & 0xFF).\(v & 0xFF)"
    }

    /// Hosts in the subnet, capped at a /24 so a big network is not swept.
    static func hosts(ip: UInt32, mask: UInt32) -> [UInt32] {
        let m = max(mask, 0xFFFF_FF00)
        let net = ip & m, bcast = net | ~m
        return (net + 1..<bcast).filter { $0 != ip }
    }

    /// True if something accepts a TCP connection on host:port within `timeout`.
    static func probe(_ host: String, port: UInt16 = 9100, timeout: TimeInterval = 0.8) async -> Bool {
        await withCheckedContinuation { cont in
            let conn = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
            let lock = NSLock()
            var done = false
            func finish(_ ok: Bool) {
                lock.lock(); defer { lock.unlock() }
                guard !done else { return }
                done = true
                conn.cancel()
                cont.resume(returning: ok)
            }
            conn.stateUpdateHandler = { s in
                switch s {
                case .ready: finish(true)
                case .failed, .waiting, .cancelled: finish(false)
                default: break
                }
            }
            conn.start(queue: .global())
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { finish(false) }
        }
    }

    /// Scans the subnet with up to 32 probes in flight. Returns open hosts.
    static func scan(progress: @escaping @Sendable (Double) -> Void) async -> [String] {
        guard let (ip, mask) = wifiAddress() else { return [] }
        let all = hosts(ip: ip, mask: mask).map(dotted)
        var found: [String] = []
        var checked = 0
        await withTaskGroup(of: (String, Bool).self) { group in
            var next = 0
            func add() {
                guard next < all.count else { return }
                let h = all[next]; next += 1
                group.addTask { (h, await probe(h)) }
            }
            for _ in 0..<min(32, all.count) { add() }
            for await (h, ok) in group {
                if ok { found.append(h) }
                checked += 1
                progress(Double(checked) / Double(all.count))
                add()
            }
        }
        return found.sorted { $0.split(separator: ".").last.flatMap { Int($0) } ?? 0 < $1.split(separator: ".").last.flatMap { Int($0) } ?? 0 }
    }
}

/// A one-page ESC/P2 or PCL test so the user can confirm the setup works.
enum TestPage {
    static func bytes(language: DriverLanguage, dpi: Int) -> [UInt8] {
        let doc = WordDocument(blocks: [
            .paragraph(Paragraph(runs: [Run(text: "PrinterOTG Writer test page", bold: true, halfPoints: 36)])),
            .paragraph(Paragraph(runs: [Run(text: "If you can read this, printing from your iPhone works.")])),
            .paragraph(Paragraph(runs: [Run(text: "Printer language: \(language.rawValue), \(dpi) dpi")])),
        ])
        return language.encoder.encode(pages: PageRenderer.bitmaps(doc, dpi: dpi))
    }
}

/// Guided setup: find the print server, name it, pick the printer language, test.
struct PrintServerSetupView: View {
    @ObservedObject var store: PrinterStore
    @StateObject private var discovery = PrinterDiscovery()
    @Environment(\.dismiss) private var dismiss
    @State private var scanned: [String] = []
    @State private var scanning = false
    @State private var progress = 0.0
    @State private var draft = SavedPrinter(name: "Epson", host: "", language: .escp2, dpi: 360)
    @State private var status = ""

    var body: some View {
        Form {
            Section {
                Text("Plug the printer's USB cable into the print server, connect the server to your Wi-Fi with its own setup instructions, then find it here.")
                    .font(.footnote)
            }
            Section("Found on your Wi-Fi") {
                ForEach(discovery.printers) { p in
                    Button(p.name) {
                        draft.name = p.name
                        if case let .hostPort(h, port) = p.endpoint { draft.host = "\(h)"; draft.port = port.rawValue }
                        else { resolve(p.endpoint) }
                        if let l = p.language { draft.language = l }
                    }
                }
                ForEach(scanned, id: \.self) { h in Button(h) { draft.host = h; draft.port = 9100 } }
                if scanning {
                    ProgressView(value: progress) { Text("Scanning…") }
                } else {
                    Button("Scan network for print servers") { Task { await scan() } }
                }
            }
            Section("Printer") {
                TextField("Name", text: $draft.name)
                TextField("IP address", text: $draft.host).keyboardType(.numbersAndPunctuation)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Picker("Language", selection: $draft.language) {
                    ForEach(DriverLanguage.allCases) { Text($0.rawValue).tag($0) }
                }
                Picker("Resolution", selection: $draft.dpi) {
                    Text("180 dpi (dot matrix)").tag(180)
                    Text("300 dpi").tag(300)
                    Text("360 dpi").tag(360)
                }
            }
            Section {
                Button("Print Test Page") { Task { await test() } }.disabled(draft.host.isEmpty)
                Button("Save") {
                    store.printers.append(draft)
                    store.defaultId = draft.id
                    dismiss()
                }.disabled(draft.host.isEmpty || draft.name.isEmpty)
                if !status.isEmpty { Text(status).font(.footnote) }
            }
        }
        .navigationTitle("Add Print Server")
        .onAppear { discovery.start() }
        .onDisappear { discovery.stop() }
    }

    private func scan() async {
        scanning = true
        progress = 0
        let found = await SubnetScanner.scan { p in Task { @MainActor in progress = p } }
        scanned = found
        scanning = false
        status = found.isEmpty ? "No print servers answered on port 9100. Check the server is on the same Wi-Fi." : ""
    }

    private func test() async {
        status = "Sending test page…"
        do {
            try await RawSocket.send(TestPage.bytes(language: draft.language, dpi: draft.dpi), to: draft.endpoint)
            status = "Test page sent. Nothing printed? Try the other printer language."
        } catch {
            status = error.localizedDescription
        }
    }

    /// Turns a Bonjour service into an IP address so it can be saved.
    private func resolve(_ endpoint: NWEndpoint) {
        let c = NWConnection(to: endpoint, using: .tcp)
        c.stateUpdateHandler = { s in
            if case .ready = s, case let .hostPort(h, port)? = c.currentPath?.remoteEndpoint {
                var host = "\(h)"
                if let pct = host.firstIndex(of: "%") { host = String(host[..<pct]) } // drop interface scope
                Task { @MainActor in draft.host = host; draft.port = port.rawValue }
                c.cancel()
            } else if case .failed = s { c.cancel() }
        }
        c.start(queue: .main)
    }
}
