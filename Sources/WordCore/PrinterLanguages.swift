import Foundation

/// A 1-bit page image. Rows are packed MSB-first, 1 = black dot.
/// The app renders each page to this (like PrinterShare does) and a driver
/// turns it into the printer's own language.
public struct MonoBitmap: Equatable {
    public let width: Int
    public let height: Int
    public let dpi: Int
    public var bytesPerRow: Int { (width + 7) / 8 }
    public var data: [UInt8]

    public init(width: Int, height: Int, dpi: Int) {
        self.width = width
        self.height = height
        self.dpi = dpi
        data = [UInt8](repeating: 0, count: ((width + 7) / 8) * height)
    }

    public func row(_ y: Int) -> ArraySlice<UInt8> {
        data[(y * bytesPerRow)..<((y + 1) * bytesPerRow)]
    }

    public mutating func set(_ x: Int, _ y: Int, black: Bool = true) {
        guard x >= 0, y >= 0, x < width, y < height else { return }
        let i = y * bytesPerRow + x / 8
        let mask = UInt8(0x80 >> (x % 8))
        if black { data[i] |= mask } else { data[i] &= ~mask }
    }

    public func get(_ x: Int, _ y: Int) -> Bool {
        data[y * bytesPerRow + x / 8] & UInt8(0x80 >> (x % 8)) != 0
    }

    /// Thresholds 8-bit grayscale (0 = black, 255 = white) with Floyd–Steinberg
    /// dithering, so photos and grey text print legibly on mono printers.
    public static func dithered(gray: [UInt8], width: Int, height: Int, dpi: Int) -> MonoBitmap {
        var bmp = MonoBitmap(width: width, height: height, dpi: dpi)
        var err = gray.map { Int($0) }
        for y in 0..<height {
            for x in 0..<width {
                let i = y * width + x
                let old = err[i]
                let new = old < 128 ? 0 : 255
                if new == 0 { bmp.set(x, y) }
                let e = old - new
                if x + 1 < width { err[i + 1] += e * 7 / 16 }
                if y + 1 < height {
                    if x > 0 { err[i + width - 1] += e * 3 / 16 }
                    err[i + width] += e * 5 / 16
                    if x + 1 < width { err[i + width + 1] += e / 16 }
                }
            }
        }
        return bmp
    }
}

/// TIFF PackBits run-length encoding, used by ESC/P2 (`ESC . 1`) and PCL (`ESC*b2M`).
public enum PackBits {
    public static func encode<C: Collection>(_ input: C) -> [UInt8] where C.Element == UInt8 {
        let src = Array(input)
        var out: [UInt8] = []
        var i = 0
        while i < src.count {
            var run = 1
            while i + run < src.count, run < 128, src[i + run] == src[i] { run += 1 }
            if run >= 2 {
                out.append(UInt8(bitPattern: Int8(1 - run)))
                out.append(src[i])
                i += run
            } else {
                var j = i
                // Literal run until two equal bytes start a repeat.
                while j < src.count, j - i < 128,
                      !(j + 1 < src.count && src[j] == src[j + 1]) { j += 1 }
                if j == i { j = i + 1 }
                out.append(UInt8(j - i - 1))
                out += src[i..<j]
                i = j
            }
        }
        return out
    }

    public static func decode(_ src: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        var i = 0
        while i < src.count {
            let n = Int(Int8(bitPattern: src[i]))
            i += 1
            if n >= 0 {
                let end = Swift.min(src.count, i + n + 1)
                out += src[i..<end]
                i = end
            } else if n != -128, i < src.count {
                out += [UInt8](repeating: src[i], count: 1 - n)
                i += 1
            }
        }
        return out
    }
}

public protocol PrinterLanguage {
    var name: String { get }
    func encode(pages: [MonoBitmap]) -> [UInt8]
}

/// Epson ESC/P2 raster. Covers older Epson Stylus inkjets and 24-pin dot
/// matrix printers (LQ/FX ESC/P2 models) connected only by USB.
public struct EscP2: PrinterLanguage {
    public var name: String { "Epson ESC/P2" }
    /// Older USB inkjets ignore raster data until they leave IEEE 1284.4 packet mode.
    public var exitPacketMode = true
    public init(exitPacketMode: Bool = true) { self.exitPacketMode = exitPacketMode }

    public func encode(pages: [MonoBitmap]) -> [UInt8] {
        var o: [UInt8] = []
        if exitPacketMode {
            o += [0x00, 0x00, 0x00, 0x1B, 0x01] + Array("@EJL 1284.4\n@EJL     \n".utf8)
        }
        o += [0x1B, 0x40]                         // ESC @ reset
        for (index, page) in pages.enumerated() {
            let unit = 3600 / page.dpi            // dots per unit in 1/3600 in
            o += [0x1B, 0x28, 0x47, 0x01, 0x00, 0x01]                        // ESC ( G: graphics mode
            o += [0x1B, 0x28, 0x55, 0x01, 0x00, UInt8(clamping: unit)]       // ESC ( U: unit
            let len = page.height * unit
            o += [0x1B, 0x28, 0x43, 0x02, 0x00, UInt8(len & 0xFF), UInt8((len >> 8) & 0xFF)] // ESC ( C: page length
            var skip = 0
            for y in 0..<page.height {
                let row = page.row(y)
                if row.allSatisfy({ $0 == 0 }) { skip += 1; continue }
                if skip > 0 { o += vMove(skip); skip = 0 }
                // ESC . 1 v h m nL nH: compressed raster, 1 dot line, density from dpi.
                let density = UInt8(clamping: 3600 / page.dpi)
                o += [0x1B, 0x2E, 0x01, density, density, 0x01,
                      UInt8(page.width & 0xFF), UInt8((page.width >> 8) & 0xFF)]
                o += PackBits.encode(row)
                o += [0x0D]                       // CR: back to left margin
                o += vMove(1)
            }
            o += [0x0C]                           // FF: eject page
            if index == pages.count - 1 { o += [0x1B, 0x40] }
        }
        return o
    }

    /// ESC ( v: relative vertical move in units.
    private func vMove(_ n: Int) -> [UInt8] {
        [0x1B, 0x28, 0x76, 0x02, 0x00, UInt8(n & 0xFF), UInt8((n >> 8) & 0xFF)]
    }
}

/// HP PCL 3/5 raster. Accepted by most generic laser and inkjet printers,
/// including many non-HP models and USB-to-network print servers.
public struct PCL: PrinterLanguage {
    public var name: String { "PCL raster" }
    public init() {}

    public func encode(pages: [MonoBitmap]) -> [UInt8] {
        var o: [UInt8] = [0x1B, 0x45]                    // ESC E reset
        for page in pages {
            o += Array("\u{1B}*t\(page.dpi)R".utf8)    // resolution
            o += Array("\u{1B}*r\(page.width)S".utf8)  // raster width
            o += Array("\u{1B}*p0x0Y".utf8)            // cursor at top-left
            o += Array("\u{1B}*r1A".utf8)              // start raster at cursor
            o += Array("\u{1B}*b2M".utf8)              // PackBits compression
            for y in 0..<page.height {
                let packed = PackBits.encode(page.row(y))
                o += Array("\u{1B}*b\(packed.count)W".utf8) + packed
            }
            o += Array("\u{1B}*rB".utf8)               // end raster
            o += [0x0C]
        }
        o += [0x1B, 0x45]
        return o
    }
}

/// Builds an IPP/1.1 Print-Job request (RFC 8011) for network printers
/// that are not AirPrint-advertised.
public enum IPP {
    public static func printJob(printerURI: String, user: String = "mobile", jobName: String,
                                mimeType: String, requestId: UInt32 = 1, document: [UInt8]) -> [UInt8] {
        var o: [UInt8] = [0x01, 0x01, 0x00, 0x02]       // version 1.1, Print-Job
        o += [UInt8(requestId >> 24), UInt8((requestId >> 16) & 0xFF), UInt8((requestId >> 8) & 0xFF), UInt8(requestId & 0xFF)]
        o.append(0x01)                                    // operation-attributes-tag
        func attr(_ tag: UInt8, _ name: String, _ value: String) {
            let n = Array(name.utf8), v = Array(value.utf8)
            o.append(tag)
            o += [UInt8(n.count >> 8), UInt8(n.count & 0xFF)] + n
            o += [UInt8(v.count >> 8), UInt8(v.count & 0xFF)] + v
        }
        attr(0x47, "attributes-charset", "utf-8")
        attr(0x48, "attributes-natural-language", "en")
        attr(0x45, "printer-uri", printerURI)
        attr(0x42, "requesting-user-name", user)
        attr(0x42, "job-name", jobName)
        attr(0x49, "document-format", mimeType)
        o.append(0x03)                                    // end-of-attributes
        return o + document
    }
}
