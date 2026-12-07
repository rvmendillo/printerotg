import Foundation

public enum LegacyDocError: Error, Equatable {
    case notCompoundFile
    case noWordStream
    case encrypted
    case damaged(String)
}

/// Reads the text of Word 97–2003 binary documents (.doc): the OLE compound
/// file, the FIB and the piece table. Paragraphs, tabs, table cells, page
/// breaks and field results are kept; character formatting is not.
public enum LegacyDocReader {
    public static func read(_ data: Data) throws -> WordDocument {
        let cfb = try CompoundFile(data)
        guard let word = cfb.stream("WordDocument") else { throw LegacyDocError.noWordStream }
        guard word.count > 0x200, u16(word, 0) == 0xA5EC else { throw LegacyDocError.damaged("FIB") }
        let flags = u16(word, 0x0A)
        if flags & 0x0100 != 0 { throw LegacyDocError.encrypted }
        let tableName = flags & 0x0200 != 0 ? "1Table" : "0Table"
        let table = cfb.stream(tableName) ?? []

        // FibBase (32 bytes), then csw + FibRgW97, cslw + FibRgLw97, cbRgFcLcb + FibRgFcLcb.
        var o = 32
        let csw = Int(u16(word, o)); o += 2 + csw * 2
        let cslw = Int(u16(word, o)); let lw = o + 2; o += 2 + cslw * 4
        let ccpText = Int(u32(word, lw + 12))
        o += 2 // cbRgFcLcb
        let fcClx = Int(u32(word, o + 33 * 8)), lcbClx = Int(u32(word, o + 33 * 8 + 4))

        var text = ""
        if lcbClx > 0, fcClx + lcbClx <= table.count {
            text = try piecesText(table, fcClx, lcbClx, word, limit: ccpText)
        } else {
            // Non-complex file: text starts at fcMin (FibBase offset 0x18), 8-bit.
            let fcMin = Int(u32(word, 0x18))
            let end = min(word.count, fcMin + ccpText)
            if fcMin < end { text = String(decoding: word[fcMin..<end].map { $0 }, as: UTF8.self) }
        }
        return document(from: text)
    }

    private static func piecesText(_ t: [UInt8], _ fc: Int, _ lcb: Int, _ word: [UInt8], limit: Int) throws -> String {
        var i = fc
        let end = fc + lcb
        // Skip Prc entries (0x01, cb, grpprl) until the Pcdt (0x02).
        while i < end, t[i] == 0x01 { i += 3 + Int(u16(t, i + 1)) }
        guard i + 5 <= end, t[i] == 0x02 else { throw LegacyDocError.damaged("CLX") }
        let size = Int(u32(t, i + 1))
        let plc = i + 5
        let n = (size - 4) / 12
        guard n > 0, plc + size <= t.count else { throw LegacyDocError.damaged("PlcPcd") }
        var out = ""
        var total = 0
        for k in 0..<n {
            let cpStart = Int(u32(t, plc + k * 4)), cpEnd = Int(u32(t, plc + (k + 1) * 4))
            var count = max(0, cpEnd - cpStart)
            if total + count > limit { count = max(0, limit - total) }
            let pcd = plc + (n + 1) * 4 + k * 8
            let fcValue = u32(t, pcd + 2)
            if fcValue & 0x4000_0000 != 0 {
                let start = Int(fcValue & 0x3FFF_FFFF) / 2
                guard start + count <= word.count else { break }
                out += cp1252(word[start..<(start + count)])
            } else {
                let start = Int(fcValue)
                guard start + count * 2 <= word.count else { break }
                var units: [UInt16] = []
                units.reserveCapacity(count)
                for c in 0..<count { units.append(u16(word, start + c * 2)) }
                out += String(decoding: units, as: UTF16.self)
            }
            total += count
            if total >= limit { break }
        }
        return out
    }

    /// Word's special characters become plain text structure.
    static func document(from raw: String) -> WordDocument {
        var paragraphs: [Block] = []
        var current = ""
        var fieldDepth: [Bool] = []   // true while reading a field's instruction
        func endParagraph() {
            paragraphs.append(.paragraph(Paragraph(runs: current.isEmpty ? [] : [Run(text: current)])))
            current = ""
        }
        for ch in raw.unicodeScalars {
            switch ch.value {
            case 0x13: fieldDepth.append(true); continue
            case 0x14: if !fieldDepth.isEmpty { fieldDepth[fieldDepth.count - 1] = false }; continue
            case 0x15: _ = fieldDepth.popLast(); continue
            default: break
            }
            if fieldDepth.contains(true) { continue }
            switch ch.value {
            case 0x0D: endParagraph()
            case 0x07: current += "\t"          // cell / row end
            case 0x0B: current += "\n"
            case 0x0C:
                if !current.isEmpty { endParagraph() }
                paragraphs.append(.pageBreak)
            case 0x09: current += "\t"
            case 0x1E: current += "\u{2011}"
            case 0x1F, 0x01, 0x08, 0x05, 0x02, 0x03, 0x04: break
            case 0..<0x20: break
            default: current.unicodeScalars.append(ch)
            }
        }
        if !current.isEmpty { endParagraph() }
        // Rows ended with a cell mark carry a trailing tab.
        let blocks = paragraphs.map { b -> Block in
            guard case .paragraph(var p) = b, let last = p.runs.last, last.text.hasSuffix("\t") else { return b }
            p.runs[p.runs.count - 1].text = String(last.text.dropLast())
            return .paragraph(p)
        }
        return WordDocument(blocks: blocks.isEmpty ? [.paragraph(Paragraph())] : blocks)
    }

    static func cp1252<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        let high: [UInt16] = [0x20AC, 0x81, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021, 0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0x8D, 0x017D, 0x8F,
                              0x90, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014, 0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0x9D, 0x017E, 0x0178]
        return String(decoding: bytes.map { b -> UInt16 in (0x80...0x9F).contains(b) ? high[Int(b) - 0x80] : UInt16(b) }, as: UTF16.self)
    }
}

func u16(_ b: [UInt8], _ o: Int) -> UInt16 { o + 1 < b.count ? UInt16(b[o]) | UInt16(b[o + 1]) << 8 : 0 }
func u32(_ b: [UInt8], _ o: Int) -> UInt32 { UInt32(u16(b, o)) | UInt32(u16(b, o + 2)) << 16 }

/// OLE2 / Compound File Binary reader (streams by name from the root storage).
struct CompoundFile {
    let b: [UInt8]
    let sectorSize: Int
    let miniSectorSize: Int
    var fat: [UInt32] = []
    var miniFat: [UInt32] = []
    var entries: [(name: String, type: UInt8, start: UInt32, size: Int)] = []
    var miniStream: [UInt8] = []

    init(_ data: Data) throws {
        b = [UInt8](data)
        guard b.count >= 512, b.starts(with: [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]) else { throw LegacyDocError.notCompoundFile }
        sectorSize = 1 << Int(u16(b, 30))
        miniSectorSize = 1 << Int(u16(b, 32))
        guard (7...16).contains(Int(u16(b, 30))) else { throw LegacyDocError.damaged("sector size") }
        // DIFAT: 109 entries in the header, then a chain of DIFAT sectors.
        var difat: [UInt32] = (0..<109).map { u32(b, 76 + $0 * 4) }
        var next = u32(b, 68)
        var guardCount = 0
        while next < 0xFFFF_FFFA && guardCount < 10_000 {
            let off = (Int(next) + 1) * sectorSize
            guard off + sectorSize <= b.count else { break }
            for k in 0..<(sectorSize / 4 - 1) { difat.append(u32(b, off + k * 4)) }
            next = u32(b, off + sectorSize - 4)
            guardCount += 1
        }
        for s in difat where s < 0xFFFF_FFFA {
            let off = (Int(s) + 1) * sectorSize
            guard off + sectorSize <= b.count else { continue }
            for k in 0..<(sectorSize / 4) { fat.append(u32(b, off + k * 4)) }
        }
        let dir = chain(u32(b, 48))
        for k in 0..<(dir.count / 128) {
            let e = k * 128
            let nameLen = Int(u16(dir, e + 64))
            var units: [UInt16] = []
            for c in 0..<max(0, min(32, nameLen / 2 - 1)) { units.append(u16(dir, e + c * 2)) }
            entries.append((String(decoding: units, as: UTF16.self), dir[e + 66], u32(dir, e + 116), Int(u32(dir, e + 120))))
        }
        miniFat = {
            let bytes = chain(u32(b, 60))
            return (0..<(bytes.count / 4)).map { u32(bytes, $0 * 4) }
        }()
        if let root = entries.first(where: { $0.type == 5 }) {
            miniStream = Array(chain(root.start).prefix(root.size))
        }
    }

    private func chain(_ start: UInt32) -> [UInt8] {
        var out: [UInt8] = []
        var s = start
        var seen = 0
        while s < 0xFFFF_FFFA, Int(s) < fat.count || out.isEmpty, seen < 1_000_000 {
            let off = (Int(s) + 1) * sectorSize
            guard off + sectorSize <= b.count else {
                if off < b.count { out += b[off...] }
                break
            }
            out += b[off..<(off + sectorSize)]
            guard Int(s) < fat.count else { break }
            s = fat[Int(s)]
            seen += 1
        }
        return out
    }

    func stream(_ name: String) -> [UInt8]? {
        guard let e = entries.first(where: { $0.name == name && $0.type == 2 }) else { return nil }
        if e.size < 4096 {
            var out: [UInt8] = []
            var s = e.start
            var seen = 0
            while s < 0xFFFF_FFFA, out.count < e.size, seen < 1_000_000 {
                let off = Int(s) * miniSectorSize
                guard off + miniSectorSize <= miniStream.count else { break }
                out += miniStream[off..<(off + miniSectorSize)]
                guard Int(s) < miniFat.count else { break }
                s = miniFat[Int(s)]
                seen += 1
            }
            return Array(out.prefix(e.size))
        }
        return Array(chain(e.start).prefix(e.size))
    }
}
