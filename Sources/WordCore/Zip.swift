import Foundation

public enum ZipError: Error, Equatable {
    case notAZip
    case truncated
    case unsupportedMethod(UInt16)
    case badDeflate(String)
    case crcMismatch(String)
}

// MARK: - CRC-32

enum CRC32 {
    static let table: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    static func checksum(_ data: [UInt8]) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        for b in data { c = table[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        return c ^ 0xFFFF_FFFF
    }
}

// MARK: - Byte helpers

private extension Array where Element == UInt8 {
    func u16(_ o: Int) -> UInt16 { UInt16(self[o]) | UInt16(self[o + 1]) << 8 }
    func u32(_ o: Int) -> UInt32 { UInt32(u16(o)) | UInt32(u16(o + 2)) << 16 }
    mutating func put16(_ v: UInt16) { append(UInt8(v & 0xFF)); append(UInt8(v >> 8)) }
    mutating func put32(_ v: UInt32) { put16(UInt16(v & 0xFFFF)); put16(UInt16(v >> 16)) }
}

// MARK: - Reader

/// Minimal ZIP reader: central directory, stored (0) and deflate (8) entries.
/// Enough for OOXML packages (.docx/.dotx/.docm) and ODF (.odt).
public struct ZipArchive {
    public private(set) var entries: [String: [UInt8]] = [:]
    /// Entry names in archive order, so a rewrite keeps the original ordering.
    public private(set) var order: [String] = []

    public init(data: Data) throws {
        let b = [UInt8](data)
        guard b.count >= 22 else { throw ZipError.notAZip }
        // Find End Of Central Directory record, scanning back over a comment of up to 64 KiB.
        var eocd = -1
        var i = b.count - 22
        let stop = Swift.max(0, b.count - 22 - 0xFFFF)
        while i >= stop {
            if b.u32(i) == 0x0605_4B50 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { throw ZipError.notAZip }
        let count = Int(b.u16(eocd + 10))
        var p = Int(b.u32(eocd + 16))
        for _ in 0..<count {
            guard p + 46 <= b.count, b.u32(p) == 0x0201_4B50 else { throw ZipError.truncated }
            let method = b.u16(p + 10)
            let crc = b.u32(p + 16)
            let csize = Int(b.u32(p + 20))
            let usize = Int(b.u32(p + 24))
            let nlen = Int(b.u16(p + 28)), xlen = Int(b.u16(p + 30)), clen = Int(b.u16(p + 32))
            let local = Int(b.u32(p + 42))
            guard p + 46 + nlen <= b.count else { throw ZipError.truncated }
            let name = String(decoding: b[(p + 46)..<(p + 46 + nlen)], as: UTF8.self)
            p += 46 + nlen + xlen + clen

            guard local + 30 <= b.count, b.u32(local) == 0x0403_4B50 else { throw ZipError.truncated }
            let start = local + 30 + Int(b.u16(local + 26)) + Int(b.u16(local + 28))
            guard start + csize <= b.count else { throw ZipError.truncated }
            let raw = Array(b[start..<(start + csize)])
            let content: [UInt8]
            switch method {
            case 0: content = raw
            case 8: content = try Inflate.inflate(raw, expectedSize: usize)
            default: throw ZipError.unsupportedMethod(method)
            }
            if name.hasSuffix("/") { continue }
            guard CRC32.checksum(content) == crc else { throw ZipError.crcMismatch(name) }
            entries[name] = content
            order.append(name)
        }
    }

    public func string(_ name: String) -> String? {
        entries[name].map { String(decoding: $0, as: UTF8.self) }
    }
}

// MARK: - Writer

/// ZIP writer using the stored method. Stored entries are valid in every
/// consumer of OOXML (Word, WPS Office, OfficeSuite, LibreOffice).
public struct ZipWriter {
    private var out: [UInt8] = []
    private var central: [UInt8] = []
    private var count: UInt16 = 0

    public init() {}

    public mutating func add(_ name: String, _ content: [UInt8]) {
        let nameBytes = Array(name.utf8)
        let crc = CRC32.checksum(content)
        let offset = UInt32(out.count)
        // DOS date 1980-01-01 00:00 keeps output reproducible.
        let time: UInt16 = 0, date: UInt16 = 0x21

        out.put32(0x0403_4B50); out.put16(20); out.put16(0x0800); out.put16(0)
        out.put16(time); out.put16(date); out.put32(crc)
        out.put32(UInt32(content.count)); out.put32(UInt32(content.count))
        out.put16(UInt16(nameBytes.count)); out.put16(0)
        out += nameBytes
        out += content

        central.put32(0x0201_4B50); central.put16(20); central.put16(20); central.put16(0x0800); central.put16(0)
        central.put16(time); central.put16(date); central.put32(crc)
        central.put32(UInt32(content.count)); central.put32(UInt32(content.count))
        central.put16(UInt16(nameBytes.count)); central.put16(0); central.put16(0)
        central.put16(0); central.put16(0); central.put32(0); central.put32(offset)
        central += nameBytes
        count += 1
    }

    public mutating func add(_ name: String, _ text: String) { add(name, Array(text.utf8)) }

    public func finish() -> Data {
        var all = out
        let cdOffset = UInt32(all.count)
        all += central
        all.put32(0x0605_4B50); all.put16(0); all.put16(0)
        all.put16(count); all.put16(count)
        all.put32(UInt32(central.count)); all.put32(cdOffset); all.put16(0)
        return Data(all)
    }
}

// MARK: - Inflate (RFC 1951)

enum Inflate {
    private struct Bits {
        let d: [UInt8]
        var pos = 0, bit = 0
        mutating func read(_ n: Int) throws -> Int {
            var v = 0
            for k in 0..<n {
                guard pos < d.count else { throw ZipError.badDeflate("eof") }
                v |= Int((d[pos] >> UInt8(bit)) & 1) << k
                bit += 1
                if bit == 8 { bit = 0; pos += 1 }
            }
            return v
        }
        mutating func align() { if bit != 0 { bit = 0; pos += 1 } }
    }

    /// Canonical Huffman table: counts per length and symbols sorted by code.
    private struct Huffman {
        var counts = [Int](repeating: 0, count: 16)
        var symbols: [Int] = []
        init(lengths: [Int]) {
            for l in lengths { counts[l] += 1 }
            counts[0] = 0
            var offs = [Int](repeating: 0, count: 16)
            for l in 1..<16 { offs[l] = offs[l - 1] + counts[l - 1] }
            symbols = [Int](repeating: 0, count: lengths.count)
            for (s, l) in lengths.enumerated() where l != 0 {
                symbols[offs[l]] = s
                offs[l] += 1
            }
        }
        func decode(_ b: inout Bits) throws -> Int {
            var code = 0, first = 0, index = 0
            for len in 1..<16 {
                code |= try b.read(1)
                let c = counts[len]
                if code - c < first { return symbols[index + (code - first)] }
                index += c
                first = (first + c) << 1
                code <<= 1
            }
            throw ZipError.badDeflate("bad code")
        }
    }

    private static let lenBase = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258]
    private static let lenExtra = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0]
    private static let distBase = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577]
    private static let distExtra = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13]
    private static let fixedLit: Huffman = {
        var l = [Int](repeating: 8, count: 288)
        for i in 144..<256 { l[i] = 9 }
        for i in 256..<280 { l[i] = 7 }
        return Huffman(lengths: l)
    }()
    private static let fixedDist = Huffman(lengths: [Int](repeating: 5, count: 30))

    static func inflate(_ data: [UInt8], expectedSize: Int = 0) throws -> [UInt8] {
        var b = Bits(d: data)
        var out: [UInt8] = []
        out.reserveCapacity(expectedSize)
        var final = 0
        repeat {
            final = try b.read(1)
            switch try b.read(2) {
            case 0:
                b.align()
                guard b.pos + 4 <= data.count else { throw ZipError.badDeflate("stored header") }
                let len = Int(data[b.pos]) | Int(data[b.pos + 1]) << 8
                b.pos += 4
                guard b.pos + len <= data.count else { throw ZipError.badDeflate("stored len") }
                out += data[b.pos..<(b.pos + len)]
                b.pos += len
            case 1:
                try codes(&b, &out, fixedLit, fixedDist)
            case 2:
                let hlit = try b.read(5) + 257, hdist = try b.read(5) + 1, hclen = try b.read(4) + 4
                let order = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]
                var cl = [Int](repeating: 0, count: 19)
                for i in 0..<hclen { cl[order[i]] = try b.read(3) }
                let clh = Huffman(lengths: cl)
                var lens: [Int] = []
                while lens.count < hlit + hdist {
                    let sym = try clh.decode(&b)
                    switch sym {
                    case 0..<16: lens.append(sym)
                    case 16:
                        guard let prev = lens.last else { throw ZipError.badDeflate("repeat") }
                        lens += [Int](repeating: prev, count: 3 + (try b.read(2)))
                    case 17: lens += [Int](repeating: 0, count: 3 + (try b.read(3)))
                    default: lens += [Int](repeating: 0, count: 11 + (try b.read(7)))
                    }
                }
                guard lens.count == hlit + hdist else { throw ZipError.badDeflate("lengths") }
                try codes(&b, &out, Huffman(lengths: Array(lens[0..<hlit])), Huffman(lengths: Array(lens[hlit...])))
            default:
                throw ZipError.badDeflate("block type")
            }
        } while final == 0
        return out
    }

    private static func codes(_ b: inout Bits, _ out: inout [UInt8], _ lit: Huffman, _ dist: Huffman) throws {
        while true {
            let sym = try lit.decode(&b)
            if sym < 256 { out.append(UInt8(sym)); continue }
            if sym == 256 { return }
            let li = sym - 257
            guard li < lenBase.count else { throw ZipError.badDeflate("length symbol") }
            let len = lenBase[li] + (try b.read(lenExtra[li]))
            let di = try dist.decode(&b)
            guard di < distBase.count else { throw ZipError.badDeflate("distance symbol") }
            let d = distBase[di] + (try b.read(distExtra[di]))
            guard d <= out.count else { throw ZipError.badDeflate("distance too far") }
            let start = out.count - d
            for k in 0..<len { out.append(out[start + k]) }
        }
    }
}
