import Foundation
import Compression

// Minimal reader for OpenStreetMap PBF files (protobuf + zlib), only what routing needs:
// highway ways (tags and node references) and the coordinates of nodes.

/// Reads protobuf fields from a byte range.
struct PBReader {
    let p: UnsafePointer<UInt8>
    var i = 0
    let end: Int
    init(_ p: UnsafePointer<UInt8>, _ count: Int) { self.p = p; self.end = count }
    var atEnd: Bool { i >= end }

    mutating func varint() -> UInt64 {
        var r: UInt64 = 0, s: UInt64 = 0
        while i < end {
            let b = p[i]; i += 1
            r |= UInt64(b & 0x7f) << s
            if b & 0x80 == 0 { break }
            s += 7
        }
        return r
    }
    mutating func tag() -> (field: Int, wire: Int)? {
        if i >= end { return nil }
        let t = varint()
        return (Int(t >> 3), Int(t & 7))
    }
    /// A length-delimited field. A length that reaches beyond the data (damaged file) is cut to what is there.
    mutating func bytes() -> (UnsafePointer<UInt8>, Int) {
        let raw = varint()
        let n = raw > UInt64(max(0, end - i)) ? max(0, end - i) : Int(raw)
        let q = p + min(i, end)
        i += n
        return (q, n)
    }
    mutating func skip(_ wire: Int) {
        switch wire {
        case 0: _ = varint()
        case 1: i = min(end, i + 8)
        case 2: _ = bytes()
        case 5: i = min(end, i + 4)
        default: i = end
        }
    }
}

@inline(__always) func zigzag(_ v: UInt64) -> Int64 { Int64(bitPattern: v >> 1) ^ -Int64(bitPattern: v & 1) }

/// A PBF file mapped into memory; its data blocks can be decoded independently (and in parallel).
final class PBFFile {
    private let data: Data
    private(set) var blocks: [(off: Int, len: Int)] = []

    init(url: URL) throws {
        data = try Data(contentsOf: url, options: .alwaysMapped)
        scan()
    }

    private func scan() {
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let p = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            var i = 0
            let n = raw.count
            while i + 4 <= n {
                let hl = Int(p[i]) << 24 | Int(p[i + 1]) << 16 | Int(p[i + 2]) << 8 | Int(p[i + 3])
                i += 4
                if hl > 65_536 || i + hl > n { break }               // a header is small; anything else is not a PBF file
                var r = PBReader(p + i, hl)
                i += hl
                var type = ""
                var size = 0
                while let (f, w) = r.tag() {
                    switch (f, w) {
                    case (1, 2): let (q, c) = r.bytes(); type = String(decoding: UnsafeBufferPointer(start: q, count: c), as: UTF8.self)
                    case (3, 0): size = Int(truncatingIfNeeded: r.varint())
                    default: r.skip(w)
                    }
                }
                if size < 0 || size > 256_000_000 || i + size > n { break }
                if type == "OSMData" { blocks.append((i, size)) }
                i += size
            }
        }
    }

    /// The decompressed PrimitiveBlock of block `k`.
    func decode(_ k: Int) -> [UInt8] {
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> [UInt8] in
            guard let p = raw.bindMemory(to: UInt8.self).baseAddress else { return [] }
            guard blocks[k].off + blocks[k].len <= raw.count else { return [] }
            var r = PBReader(p + blocks[k].off, blocks[k].len)
            var rawSize = 0
            var plain: (UnsafePointer<UInt8>, Int)?
            var z: (UnsafePointer<UInt8>, Int)?
            while let (f, w) = r.tag() {
                switch (f, w) {
                case (1, 2): plain = r.bytes()
                case (2, 0): rawSize = Int(truncatingIfNeeded: r.varint())
                case (3, 2): z = r.bytes()
                default: r.skip(w)
                }
            }
            if let pl = plain { return Array(UnsafeBufferPointer(start: pl.0, count: pl.1)) }
            guard let z, rawSize > 0, rawSize <= 256_000_000, z.1 > 6 else { return [] }
            var out = [UInt8](repeating: 0, count: rawSize)
            // zlib stream = 2 byte header + raw deflate + 4 byte checksum; Compression wants the raw deflate part
            let n = out.withUnsafeMutableBufferPointer { compression_decode_buffer($0.baseAddress!, rawSize, z.0 + 2, z.1 - 6, nil, COMPRESSION_ZLIB) }
            return n == rawSize ? out : []
        }
    }
}

/// The parts of a PrimitiveBlock we need.
struct PrimBlock {
    var strings: [(UnsafePointer<UInt8>, Int)] = []
    var granularity = 100
    var latOffset = 0, lonOffset = 0
    var groups: [(UnsafePointer<UInt8>, Int)] = []

    init(_ p: UnsafePointer<UInt8>, _ n: Int) {
        var r = PBReader(p, n)
        while let (f, w) = r.tag() {
            switch (f, w) {
            case (1, 2):
                let (q, c) = r.bytes()
                var s = PBReader(q, c)
                while let (f2, w2) = s.tag() {
                    if f2 == 1 && w2 == 2 { strings.append(s.bytes()) } else { s.skip(w2) }
                }
            case (2, 2): groups.append(r.bytes())
            case (17, 0): granularity = Int(truncatingIfNeeded: r.varint())
            case (19, 0): latOffset = Int(Int64(bitPattern: r.varint()))
            case (20, 0): lonOffset = Int(Int64(bitPattern: r.varint()))
            default: r.skip(w)
            }
        }
    }

    func string(_ idx: Int) -> String {
        guard idx >= 0 && idx < strings.count else { return "" }
        let (q, c) = strings[idx]
        return String(decoding: UnsafeBufferPointer(start: q, count: c), as: UTF8.self)
    }
}

@inline(__always) func forEachPacked(_ q: UnsafePointer<UInt8>, _ c: Int, _ body: (UInt64) -> Void) {
    var r = PBReader(q, c)
    while !r.atEnd { body(r.varint()) }
}
