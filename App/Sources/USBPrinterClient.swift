import Foundation
#if canImport(IOKit)
import IOKit
#endif

/// Talks to the PrinterOTGDriver DriverKit extension, which owns the USB
/// printer-class interface (class 7) of a printer plugged in through a
/// USB-C OTG adapter. DriverKit runs only on iPads with an M1 chip or later
/// (iPadOS 16+), and the user must enable the driver once in
/// Settings > General > Drivers (or the app's page in Settings).
struct USBPrinterClient {
    enum Failure: LocalizedError {
        case unsupportedDevice, noPrinter, open(Int32), write(Int32)
        var errorDescription: String? {
            switch self {
            case .unsupportedDevice: return "USB printing needs an iPad with an M1 chip or later. Use AirPrint or a network print server instead."
            case .noPrinter: return "No USB printer found. Check the OTG adapter and cable, power on the printer, and enable the PrinterOTG driver in Settings."
            case .open(let r): return "Could not open the USB driver (\(r))."
            case .write(let r): return "USB transfer failed (\(r)). The printer may be out of paper or offline."
            }
        }
    }

    /// Must match kPrintSelector and kMaxChunk in PrinterOTGDriver.cpp.
    static let printSelector: UInt32 = 0
    static let maxChunk = 4096

    static var availabilityText: String {
        "Needs an iPad with M1 or later, a USB-C to USB-A/B adapter, and the PrinterOTG driver enabled in Settings."
    }

    func send(_ bytes: [UInt8]) throws {
        #if canImport(IOKit)
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceNameMatching("PrinterOTGDriver"))
        guard service != 0 else { throw Failure.noPrinter }
        defer { IOObjectRelease(service) }
        var conn: io_connect_t = 0
        let r = IOServiceOpen(service, mach_task_self_, 0, &conn)
        guard r == KERN_SUCCESS else { throw Failure.open(r) }
        defer { IOServiceClose(conn) }
        var offset = 0
        while offset < bytes.count {
            let end = min(offset + Self.maxChunk, bytes.count)
            let rc = bytes[offset..<end].withUnsafeBytes { buf in
                IOConnectCallStructMethod(conn, Self.printSelector, buf.baseAddress, buf.count, nil, nil)
            }
            guard rc == KERN_SUCCESS else { throw Failure.write(rc) }
            offset = end
        }
        #else
        throw Failure.unsupportedDevice
        #endif
    }
}
