import CoreGraphics
import Foundation
import Metal

/// A rectangle in 8×8 tile units.
public struct Codec4TileRect: Equatable, Hashable {
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public struct Codec4TileGroupPacket: Equatable {
    public let rect: Codec4TileRect
    /// The complete 0x40 payload for `DL3DataBlock.storeBlock`.
    public let payload: Data

    public init(rect: Codec4TileRect, payload: Data) {
        self.rect = rect
        self.payload = payload
    }
}

public struct Codec4QuantTable: Equatable {
    /// Subband index of each coefficient in wire order: DC, then HL/LH/HH at levels 3, 2, and 1.
    public static let bandByCoefficient: [Int] = [
        0, 1, 2, 3,
        4, 4, 4, 4, 5, 5, 5, 5, 6, 6, 6, 6,
        7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7,
        8, 8, 8, 8, 8, 8, 8, 8, 8, 8, 8, 8, 8, 8, 8, 8,
        9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9,
    ]

    public let tableId: UInt8
    public let lumaQ: [UInt16]
    public let chromaQ: [UInt16]

    public init(tableId: UInt8, lumaQ: [UInt16], chromaQ: [UInt16]) {
        precondition(tableId < 8, "Type-2 tile groups address quant tables 0 through 7")
        precondition(lumaQ.count == 10 && chromaQ.count == 10 && !lumaQ.contains(0) && !chromaQ.contains(0))
        self.tableId = tableId
        self.lumaQ = lumaQ
        self.chromaQ = chromaQ
    }

    public static let lossless: Codec4QuantTable = {
        let ones = Array(repeating: UInt16(1), count: 10)
        return Codec4QuantTable(tableId: 0, lumaQ: ones, chromaQ: ones)
    }()

    public static let balanced = Codec4QuantTable(
        tableId: 1,
        lumaQ: [1, 1, 1, 2, 2, 2, 3, 3, 3, 5],
        chromaQ: [1, 1, 1, 2, 3, 3, 4, 5, 5, 7]
    )

    public static let fast = Codec4QuantTable(
        tableId: 2,
        lumaQ: [1, 2, 2, 3, 5, 5, 7, 8, 8, 12],
        chromaQ: [1, 3, 3, 4, 7, 7, 10, 12, 12, 18]
    )

    /// DL-6950 Type-2 NM24 high-quality quantization profile (`tableId = 0`).
    public static let dl6950Sharp = Codec4QuantTable(
        tableId: 0,
        lumaQ: [16, 16, 16, 32, 4, 4, 8, 2, 2, 4],
        chromaQ: [64, 32, 32, 32, 16, 16, 32, 32, 32, 64]
    )

    public func toDL3QuantBlock() -> DL3DataBlock {
        precondition(tableId < 4, "Codec 4 tile groups address quant tables 0 through 3")
        // quantTable fills the two unused slots in each plane with 1.
        return DL3DataBlock.quantTable(
            tableId: tableId,
            qDCY: lumaQ[0], qDCCb: chromaQ[0], qDCCr: chromaQ[0],
            acY: lumaQ, acCb: chromaQ, acCr: chromaQ
        )
    }

    public func reciprocalTableFloats() -> [Float] {
        var result: [Float] = []
        result.reserveCapacity(20)
        for q in lumaQ { result.append(1 / Float(q)) }
        for q in chromaQ { result.append(1 / Float(q)) }
        return result
    }
}

public struct Codec4HuffmanSet {
    public enum Table: UInt8, CaseIterable {
        case lumaAC = 6
        case chromaAC = 7
        case dc = 8
        case lumaEOB = 9
        case chromaEOB = 10
    }

    fileprivate struct Codebook {
        let lengthCounts: [UInt16]
        let minimumLength: Int
        // The low 24 bits hold the reversed canonical code; the high byte holds its length.
        let codes: ContiguousArray<UInt32>

        init(lengthCounts: [UInt16]) {
            self.lengthCounts = lengthCounts
            minimumLength = lengthCounts.firstIndex(where: { $0 != 0 })! + 1
            let ranges = DL3CanonicalHuffmanTable.packHardwareDecodeTable(lengthCounts: lengthCounts)
            var codes = ContiguousArray<UInt32>()
            codes.reserveCapacity(lengthCounts.reduce(0) { $0 + Int($1) })
            for (i, count) in lengthCounts.enumerated() where count != 0 {
                let length = i + 1
                let limit = ranges[i].limit
                for code in (limit - UInt32(count))..<limit {
                    var reversed: UInt32 = 0
                    var rest = code
                    for _ in 0..<length {
                        reversed = (reversed << 1) | (rest & 1)
                        rest >>= 1
                    }
                    codes.append((UInt32(length) << 24) | reversed)
                }
            }
            self.codes = codes
        }

        @inline(__always)
        private func code(for symbol: UInt16) -> UInt32 {
            let index = Int(symbol)
            return codes.withUnsafeBufferPointer { buffer in
                precondition(index < buffer.count, "Huffman symbol \(symbol) exceeds codebook size \(buffer.count)")
                return buffer.baseAddress![index]
            }
        }

        @inline(__always)
        func bitLength(of symbol: UInt16) -> Int {
            Int(code(for: symbol) >> 24)
        }

        @inline(__always)
        @discardableResult
        func encodeSymbol(_ symbol: UInt16, to writer: inout DL3LSBBitWriter) -> Int {
            let packed = code(for: symbol)
            let length = Int(packed >> 24)
            writer.writeBits(packed & 0x00ff_ffff, length: length)
            return length
        }

        @inline(__always)
        func encodeSymbol<Writer: BitSink>(_ symbol: UInt16, to writer: inout Writer) {
            let packed = code(for: symbol)
            writer.writeBits(packed & 0x00ff_ffff, length: Int(packed >> 24))
        }
    }

    /// DL-6950 Exp-Golomb signed Huffman length counts (8191 symbols for `-4095..+4095`, 1..24 bits).
    public static let dl6950ExpGolomb8191: [UInt16] = [
        1, 0, 2, 0, 4, 0, 8, 0, 16, 0, 32, 0, 64, 0, 128, 0, 256, 0, 512, 0, 1024, 0, 2048, 4096,
    ]
    /// DL-6950 4-bit `quantId` Huffman length counts.
    public static let dl6950QuantId4Bit: [UInt16] = [0, 0, 0, 16]

    // The decoder derives each symbol from its code's canonical rank. Use contiguous
    // ZigZag ranks, with short codes for small magnitudes and no escapes or gaps.
    private static let signed = Codebook(lengthCounts: [
        0, 1, 0, 3, 0, 12, 0, 0, 48, 0, 192, 0, 0, 768, 0, 0, 3072, 0, 61440,
    ])
    private static let eob = Codebook(lengthCounts: [0, 0, 0, 0, 0, 64])

    public init() {}

    public static func zigZag(_ s: Int16) -> UInt16 {
        UInt16(bitPattern: (s &<< 1) ^ (s >> 15))
    }

    public static func unZigZag(_ u: UInt16) -> Int16 {
        Int16(bitPattern: (u >> 1) ^ (0 &- (u & 1)))
    }

    public func lengthCounts(for table: Table) -> [UInt16] {
        codebook(for: table).lengthCounts
    }

    public func encodeSymbol(_ symbol: UInt16, to writer: inout DL3LSBBitWriter, table: Table) {
        codebook(for: table).encodeSymbol(symbol, to: &writer)
    }

    public func toDL3HuffmanBlocks() -> [DL3DataBlock] {
        Table.allCases.map { .huffmanPackedTable(tableId: $0.rawValue, lengthCounts: lengthCounts(for: $0)) }
    }

    fileprivate func codebook(for table: Table) -> Codebook {
        switch table {
        case .lumaAC, .chromaAC, .dc: return Self.signed
        case .lumaEOB, .chromaEOB: return Self.eob
        }
    }
}

fileprivate protocol BitSink {
    var didOverflow: Bool { get }
    mutating func writeBits(_ code: UInt32, length: Int)
    mutating func align16() -> Int
}

extension DL3LSBBitWriter: BitSink {
    fileprivate var didOverflow: Bool { false }
}

/// Zero-copy LSB-first bitstream writer writing directly into a pre-sized slab buffer.
fileprivate struct SlabBitWriter: BitSink {
    let base: UnsafeMutablePointer<UInt8>
    let startOffset: Int
    let limitOffset: Int
    private(set) var offset: Int
    private(set) var streamStart: Int
    private(set) var didOverflow: Bool = false
    private var accum: UInt64 = 0
    private var bitCount: Int = 0

    init(base: UnsafeMutablePointer<UInt8>, startOffset: Int, prefixSize: Int, limitOffset: Int) {
        self.base = base
        self.startOffset = startOffset
        self.limitOffset = limitOffset
        self.offset = startOffset + prefixSize
        self.streamStart = startOffset + prefixSize
        if self.offset > limitOffset {
            self.didOverflow = true
        }
    }

    @inline(__always)
    mutating func writeBits(_ code: UInt32, length: Int) {
        guard length > 0 else { return }
        accum |= UInt64(code) << bitCount
        bitCount += length
        while bitCount >= 32 {
            if offset + 4 <= limitOffset {
                let word = UInt32(truncatingIfNeeded: accum)
                base[offset] = UInt8(truncatingIfNeeded: word)
                base[offset + 1] = UInt8(truncatingIfNeeded: word >> 8)
                base[offset + 2] = UInt8(truncatingIfNeeded: word >> 16)
                base[offset + 3] = UInt8(truncatingIfNeeded: word >> 24)
                offset += 4
            } else {
                didOverflow = true
            }
            accum >>= 32
            bitCount -= 32
        }
    }

    mutating func align16() -> Int {
        while bitCount > 0 {
            if offset < limitOffset {
                base[offset] = UInt8(truncatingIfNeeded: accum)
                offset += 1
            } else {
                didOverflow = true
            }
            accum >>= 8
            bitCount -= 8
        }
        if (offset - streamStart) & 1 != 0 {
            if offset < limitOffset {
                base[offset] = 0
                offset += 1
            } else {
                didOverflow = true
            }
        }
        accum = 0
        bitCount = 0
        streamStart = offset
        return offset - startOffset
    }
}

fileprivate protocol Codec4TileReader {
    func coefficient(_ index: Int) -> Int16
    func trailingZeros(in plane: Int) -> UInt8
}

/// DL-6950 decoder profile 0x0304. Opcode 0x40 also serves the older IFB codec,
/// but the two profiles differ in position fields, flag bits, and entropy tables.
public enum DL6950Type2Codec {
    static let tileWidth = 8
    static let tileHeight = 2
    static let tileCount = tileWidth * tileHeight
    private static let bodyHeaderSize = 5 + 2 * tileHeight // flags, x/y, and row offsets

    public enum Profile: Equatable {
        case nm32, normal, wide

        init(pixelFormat: UInt8) {
            switch pixelFormat {
            case 1: self = .nm32
            case 2: self = .normal
            case 3: self = .wide
            default: preconditionFailure("Unsupported Type-2 pixel format \(pixelFormat)")
            }
        }

        var coarseWireScale: UInt16 { self == .wide ? 4 : 1 }

        func quantization(for table: Codec4QuantTable) -> Codec4QuantTable {
            // Unnormalized 8x8 Haar gives luma DC differences up to 16320 and
            // chroma differences up to 32640. Coarse AC maxima are half those;
            // at the next two levels each Haar support is four times smaller.
            // Keep absolute DC quantization and all AC ranks inside their books.
            let narrow = self == .normal
            var y = table.lumaQ
            var c = table.chromaQ
            let coarseLimit = UInt16.max / coarseWireScale
            for band in 0..<7 {
                let minY: UInt16 = band < 4 ? (narrow ? 16 : 4) : (narrow ? 4 : 1)
                // NM24 quantization floors: chroma DC floor 64, coarse AC floor 32.
                let minC: UInt16
                if narrow {
                    minC = band == 0 ? 64 : (band < 4 ? 32 : 4)
                } else {
                    minC = band == 0 ? 8 : (band < 4 ? 4 : 1)
                }
                let ceiling = band < 4 ? coarseLimit : UInt16.max
                y[band] = min(max(y[band], minY), ceiling)
                c[band] = min(max(c[band], minC), ceiling)
            }
            return Codec4QuantTable(tableId: table.tableId, lumaQ: y, chromaQ: c)
        }

        func wireDivisors(_ coefficients: [UInt16]) -> [UInt16] {
            // The extra slots (4 and 8) are scale multipliers. Wide mode's
            // four coarse wire divisors are four times the software divisors.
            let scale = coarseWireScale
            return [
                coefficients[0] * scale, coefficients[1] * scale, coefficients[2] * scale, coefficients[3] * scale,
                1, coefficients[4], coefficients[5], coefficients[6],
                1, coefficients[7], coefficients[8], coefficients[9],
            ]
        }
    }

    private struct Books {
        let yAC: Codec4HuffmanSet.Codebook
        let chromaACAndDC: Codec4HuffmanSet.Codebook

        init(y: [UInt16], chromaAndDC: [UInt16]) {
            yAC = .init(lengthCounts: y)
            chromaACAndDC = .init(lengthCounts: chromaAndDC)
        }
    }

    // Canonical Exp-Golomb Huffman codebooks for normal (NM24) and wide (NM32/wide) profiles.
    private static let normalBooks = Books(
        y: [1, 0, 2, 0, 4, 0, 8, 0, 16, 0, 32, 0, 64, 0, 128, 0, 256, 512],
        chromaAndDC: [1, 0, 2, 0, 4, 0, 8, 0, 16, 0, 32, 0, 64, 0, 128, 0, 256, 0, 512, 1024]
    )
    private static let wideBooks = Books(
        y: [1, 0, 2, 0, 4, 0, 8, 0, 16, 0, 32, 0, 64, 0, 128, 0, 256, 0, 512, 0, 1024, 2048],
        chromaAndDC: Codec4HuffmanSet.dl6950ExpGolomb8191
    )
    private static let eob = Codec4HuffmanSet.Codebook(
        lengthCounts: [1, 0, 2, 0, 4, 0, 8, 0, 16, 0, 32, 0, 64, 127, 2]
    )

    private static func books(for profile: Profile) -> Books {
        profile == .normal ? normalBooks : wideBooks
    }

    static func buildInitBlocks(
        width: UInt16, height: UInt16, strideBytes: UInt16, pixelFormat: UInt8, quantTable: Codec4QuantTable
    ) -> [DL3DataBlock] {
        let profile = Profile(pixelFormat: pixelFormat)
        let books = books(for: profile)
        let quant = profile.quantization(for: quantTable)
        let chroma = profile.wireDivisors(quant.chromaQ)
        return [
            .decoderInit(),
            .tileConfig(scaleX: UInt8(tileWidth), scaleY: UInt8(tileHeight)),
            .streamConfig(width: width, height: height, strideBytes: strideBytes, pixelFormat: pixelFormat, codec4: false),
            .huffmanPackedTable(tableId: 0, lengthCounts: books.yAC.lengthCounts),
            .huffmanPackedTable(tableId: 1, lengthCounts: books.chromaACAndDC.lengthCounts),
            .huffmanPackedTable(tableId: 2, lengthCounts: books.chromaACAndDC.lengthCounts),
            .huffmanPackedTable(tableId: 3, lengthCounts: Codec4HuffmanSet.dl6950QuantId4Bit),
            .huffmanPackedTable(tableId: 4, lengthCounts: eob.lengthCounts),
            .quantTable(
                tableId: quant.tableId, yACTableId: 0, cbACTableId: 1, crACTableId: 1,
                acY: profile.wireDivisors(quant.lumaQ), acCb: chroma, acCr: chroma
            ),
        ]
    }

    fileprivate static func serialize<Tile: Codec4TileReader>(
        xPixel: UInt16, yPixel: UInt16, quantTableId: UInt8, profile: Profile, tileAt: (Int) -> Tile
    ) -> DL3DataBlock {
        let books = books(for: profile)
        func encode(maxAC: Int) -> DL3DataBlock? {
            serialize(xPixel: xPixel, yPixel: yPixel, quantTableId: quantTableId,
                      books: books, maxAC: maxAC, tileAt: tileAt)
        }

        if let block = encode(maxAC: 63) { return block }
        // Positioned groups cannot be split. Keep every DC and as many low-frequency
        // AC coefficients as the packet budget permits, using the same quant table.
        var cutoff = packetACCutoff(books: books, tileAt: tileAt)
        while cutoff > 0 {
            if let block = encode(maxAC: cutoff) { return block }
            cutoff -= 1
        }
        guard let block = encode(maxAC: 0) else {
            preconditionFailure("Type-2 DC-only group exceeds the DataBlock size limit")
        }
        return block
    }

    private static func serialize<Tile: Codec4TileReader>(
        xPixel: UInt16, yPixel: UInt16, quantTableId: UInt8, books: Books,
        maxAC: Int, tileAt: (Int) -> Tile
    ) -> DL3DataBlock? {
        var writer = DL3LSBBitWriter(prefixSize: bodyHeaderSize)
        guard let header = writeGroupBitstream(books: books, maxAC: maxAC, tileAt: tileAt, to: &writer),
              var body = writer.finishAligned16(maxBytes: DL3DataBlock.maxTotalBytes - 3) else {
            return nil
        }
        body[0] = 0x88 | (quantTableId & 7) | (header.invertLuma ? 0x40 : 0)
        putU16LE(xPixel, into: &body, at: 1)
        putU16LE(yPixel, into: &body, at: 3)
        putU16LE(header.row0, into: &body, at: 5)
        putU16LE(header.row1, into: &body, at: 7)
        return DL3DataBlock(opcode: .codec4TileGroup, body: body)
    }

    fileprivate static func serializeSliceIntoSlabs(
        groups: [Codec4TileRect],
        range: Range<Int>,
        tiles: MetalCodec4Encoder.TileBuffer,
        quantTableId: UInt8,
        profile: Profile,
        maxPayloadBytes: Int
    ) -> [Data] {
        guard !range.isEmpty else { return [] }
        let books = books(for: profile)
        let slabCapacity = max(maxPayloadBytes, DL3DataBlock.maxTotalBytes)
        var slabs: [Data] = []
        slabs.reserveCapacity(max(1, (range.count * 256) / max(1, maxPayloadBytes)))

        var slab = Data(count: slabCapacity)
        var slabOffset = 0

        func flushSlab() {
            guard slabOffset > 0 else { return }
            slab.count = slabOffset
            slabs.append(slab)
            slab = Data(count: slabCapacity)
            slabOffset = 0
        }

        for groupIndex in range {
            let group = groups[groupIndex]
            let xPixel = UInt16(group.x * 8)
            let yPixel = UInt16(group.y * 8)
            let first = groupIndex * tileCount

            // Minimum Type-2 DataBlock is 24 bytes (3 + 9 + 12); flush early if it cannot fit.
            if slabOffset > 0 && slabOffset + 24 > maxPayloadBytes {
                flushSlab()
            }

            let firstLimit = slabOffset > 0
                ? min(slabOffset + DL3DataBlock.maxTotalBytes, maxPayloadBytes)
                : min(slabCapacity, DL3DataBlock.maxTotalBytes)
            let written: Int? = slab.withUnsafeMutableBytes { raw in
                let base = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                return encodeGroupDirectly(
                    into: base, blockStart: slabOffset, limitOffset: firstLimit,
                    xPixel: xPixel, yPixel: yPixel, quantTableId: quantTableId,
                    books: books, maxAC: 63, tileAt: { tiles[first + $0] }
                )
            }
            if let bytesWritten = written {
                slabOffset += bytesWritten
                continue
            }

            if slabOffset > 0 {
                flushSlab()
                let retryWritten: Int? = slab.withUnsafeMutableBytes { raw in
                    let base = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                    return encodeGroupDirectly(
                        into: base, blockStart: 0, limitOffset: DL3DataBlock.maxTotalBytes,
                        xPixel: xPixel, yPixel: yPixel, quantTableId: quantTableId,
                        books: books, maxAC: 63, tileAt: { tiles[first + $0] }
                    )
                }
                if let bytesWritten = retryWritten {
                    slabOffset = bytesWritten
                    continue
                }
            }

            // Rare fallback: dense single group exceeds DL3DataBlock.maxTotalBytes at maxAC = 63.
            var cutoff = packetACCutoff(books: books, tileAt: { tiles[first + $0] })
            var fallbackWritten: Int?
            while cutoff > 0 {
                fallbackWritten = slab.withUnsafeMutableBytes { raw in
                    let base = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                    return encodeGroupDirectly(
                        into: base, blockStart: 0, limitOffset: DL3DataBlock.maxTotalBytes,
                        xPixel: xPixel, yPixel: yPixel, quantTableId: quantTableId,
                        books: books, maxAC: cutoff, tileAt: { tiles[first + $0] }
                    )
                }
                if fallbackWritten != nil { break }
                cutoff -= 1
            }
            if fallbackWritten == nil {
                fallbackWritten = slab.withUnsafeMutableBytes { raw in
                    let base = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                    return encodeGroupDirectly(
                        into: base, blockStart: 0, limitOffset: DL3DataBlock.maxTotalBytes,
                        xPixel: xPixel, yPixel: yPixel, quantTableId: quantTableId,
                        books: books, maxAC: 0, tileAt: { tiles[first + $0] }
                    )
                }
            }
            guard let bytesWritten = fallbackWritten else {
                preconditionFailure("Type-2 DC-only group exceeds the DataBlock size limit")
            }
            slabOffset = bytesWritten
        }

        if slabOffset > 0 {
            slab.count = slabOffset
            slabs.append(slab)
        }
        return slabs
    }

    private static func encodeGroupDirectly<Tile: Codec4TileReader>(
        into base: UnsafeMutablePointer<UInt8>,
        blockStart: Int,
        limitOffset: Int,
        xPixel: UInt16,
        yPixel: UInt16,
        quantTableId: UInt8,
        books: Books,
        maxAC: Int,
        tileAt: (Int) -> Tile
    ) -> Int? {
        let bodyStart = blockStart + 3
        var writer = SlabBitWriter(
            base: base, startOffset: bodyStart, prefixSize: bodyHeaderSize, limitOffset: limitOffset
        )
        guard let header = writeGroupBitstream(books: books, maxAC: maxAC, tileAt: tileAt, to: &writer) else {
            return nil
        }
        let bodyBytes = writer.align16()
        let totalBytes = 3 + bodyBytes
        guard !writer.didOverflow, blockStart + totalBytes <= limitOffset,
              totalBytes <= DL3DataBlock.maxTotalBytes else {
            return nil
        }
        let lengthField = UInt16(totalBytes - 2)
        base[blockStart] = UInt8(lengthField & 0xff)
        base[blockStart + 1] = UInt8(lengthField >> 8)
        base[blockStart + 2] = DL3VideoBlockOpcode.codec4TileGroup.rawValue
        base[bodyStart] = 0x88 | (quantTableId & 7) | (header.invertLuma ? 0x40 : 0)
        base[bodyStart + 1] = UInt8(xPixel & 0xff)
        base[bodyStart + 2] = UInt8(xPixel >> 8)
        base[bodyStart + 3] = UInt8(yPixel & 0xff)
        base[bodyStart + 4] = UInt8(yPixel >> 8)
        base[bodyStart + 5] = UInt8(header.row0 & 0xff)
        base[bodyStart + 6] = UInt8(header.row0 >> 8)
        base[bodyStart + 7] = UInt8(header.row1 & 0xff)
        base[bodyStart + 8] = UInt8(header.row1 >> 8)
        return totalBytes
    }

    private static func writeGroupBitstream<Tile: Codec4TileReader, Writer: BitSink>(
        books: Books, maxAC: Int, tileAt: (Int) -> Tile, to writer: inout Writer
    ) -> (invertLuma: Bool, row0: UInt16, row1: UInt16)? {
        // Compute lastAC once per tile/plane instead of re-scanning across EOB and AC passes.
        var lastY = SIMD16<UInt8>()
        var lastCb = SIMD16<UInt8>()
        var lastCr = SIMD16<UInt8>()
        var totalLumaLast = 0
        for index in 0..<tileCount {
            let tile = tileAt(index)
            let y = lastAC(in: tile, plane: 0, limit: maxAC)
            let cb = lastAC(in: tile, plane: 1, limit: maxAC)
            let cr = lastAC(in: tile, plane: 2, limit: maxAC)
            lastY[index] = UInt8(y)
            lastCb[index] = UInt8(cb)
            lastCr[index] = UInt8(cr)
            totalLumaLast &+= y
        }
        let invertLuma = (tileCount * 63 - totalLumaLast) > tileCount * 63 / 2

        // Wire plane order is (Cb, Cr, Y); TileResult stores [Y, Cb, Cr] (planes 0, 1, 2), so emit planes (1, 2, 0).
        for index in 0..<tileCount {
            eob.encodeSymbol(UInt16(lastCb[index]), to: &writer)
            eob.encodeSymbol(UInt16(lastCr[index]), to: &writer)
            let y = Int(lastY[index])
            eob.encodeSymbol(UInt16(invertLuma ? y : 63 - y), to: &writer)
        }

        let dc = books.chromaACAndDC
        var prevCb: Int16 = 0, prevCr: Int16 = 0, prevY: Int16 = 0
        for index in 0..<tileCount {
            let tile = tileAt(index)
            let cb = tile.coefficient(64), cr = tile.coefficient(128), y = tile.coefficient(0)
            dc.encodeSymbol(dcRank(cb, prevCb), to: &writer)
            dc.encodeSymbol(dcRank(cr, prevCr), to: &writer)
            dc.encodeSymbol(dcRank(y, prevY), to: &writer)
            (prevCb, prevCr, prevY) = (cb, cr, y)
        }
        if writer.didOverflow { return nil }

        // The opcode precedes the body; the length field does not count toward row offsets.
        let row0 = UInt16(writer.align16() + 1)
        if writer.didOverflow { return nil }
        writeACRow(0, books: books, lastCb: lastCb, lastCr: lastCr, lastY: lastY, tileAt: tileAt, to: &writer)
        if writer.didOverflow { return nil }
        let row1 = UInt16(writer.align16() + 1)
        if writer.didOverflow { return nil }
        writeACRow(1, books: books, lastCb: lastCb, lastCr: lastCr, lastY: lastY, tileAt: tileAt, to: &writer)
        if writer.didOverflow { return nil }
        return (invertLuma, row0, row1)
    }

    @inline(__always)
    private static func dcRank(_ current: Int16, _ previous: Int16) -> UInt16 {
        let delta = Int(current) - Int(previous)
        guard let signed = Int16(exactly: delta) else {
            preconditionFailure("Type-2 DC difference \(delta) exceeds the signed 16-bit range")
        }
        return Codec4HuffmanSet.zigZag(signed)
    }

    @discardableResult
    private static func forEachEOBRank<Tile: Codec4TileReader>(
        maxAC: Int, tileAt: (Int) -> Tile, visit: (UInt16) -> Void
    ) -> Bool {
        var lastY = SIMD16<UInt8>()
        var totalLumaLast = 0
        for index in 0..<tileCount {
            let y = lastAC(in: tileAt(index), plane: 0, limit: maxAC)
            lastY[index] = UInt8(y)
            totalLumaLast &+= y
        }
        let invertLuma = (tileCount * 63 - totalLumaLast) > tileCount * 63 / 2
        for index in 0..<tileCount {
            let tile = tileAt(index)
            visit(UInt16(lastAC(in: tile, plane: 1, limit: maxAC)))
            visit(UInt16(lastAC(in: tile, plane: 2, limit: maxAC)))
            let y = Int(lastY[index])
            visit(UInt16(invertLuma ? y : 63 - y))
        }
        return invertLuma
    }

    private static func forEachDCRank<Tile: Codec4TileReader>(tileAt: (Int) -> Tile, visit: (UInt16) -> Void) {
        var prevCb: Int16 = 0, prevCr: Int16 = 0, prevY: Int16 = 0
        for index in 0..<tileCount {
            let tile = tileAt(index)
            let cb = tile.coefficient(64), cr = tile.coefficient(128), y = tile.coefficient(0)
            visit(dcRank(cb, prevCb))
            visit(dcRank(cr, prevCr))
            visit(dcRank(y, prevY))
            (prevCb, prevCr, prevY) = (cb, cr, y)
        }
    }

    private static func writeACRow<Tile: Codec4TileReader, Writer: BitSink>(
        _ row: Int,
        books: Books,
        lastCb: SIMD16<UInt8>,
        lastCr: SIMD16<UInt8>,
        lastY: SIMD16<UInt8>,
        tileAt: (Int) -> Tile,
        to writer: inout Writer
    ) {
        let start = row * tileWidth
        let yBook = books.yAC
        let chromaBook = books.chromaACAndDC
        // Unrolled wire plane order: Cb (1), Cr (2), Y (0) — no temporary array allocation.
        for index in start..<(start + tileWidth) {
            let tile = tileAt(index)
            let cbLast = Int(lastCb[index])
            for c in 0..<cbLast {
                chromaBook.encodeSymbol(Codec4HuffmanSet.zigZag(tile.coefficient(65 + c)), to: &writer)
            }
            let crLast = Int(lastCr[index])
            for c in 0..<crLast {
                chromaBook.encodeSymbol(Codec4HuffmanSet.zigZag(tile.coefficient(129 + c)), to: &writer)
            }
            let yLast = Int(lastY[index])
            for c in 0..<yLast {
                yBook.encodeSymbol(Codec4HuffmanSet.zigZag(tile.coefficient(1 + c)), to: &writer)
            }
            if writer.didOverflow { return }
        }
    }

    @inline(__always)
    private static func lastAC<Tile: Codec4TileReader>(in tile: Tile, plane: Int, limit: Int) -> Int {
        let last = 63 - Int(tile.trailingZeros(in: plane))
        if last <= limit { return last }
        // A cutoff in the middle of a zero run changes EOB as well as what gets written.
        var end = limit
        while end > 0 && tile.coefficient(plane * 64 + end) == 0 { end -= 1 }
        return end
    }

    private static func packetACCutoff<Tile: Codec4TileReader>(books: Books, tileAt: (Int) -> Tile) -> Int {
        func alignedBits(_ bits: Int) -> Int { (bits + 15) & ~15 }

        var dcBits = 0
        forEachDCRank(tileAt: tileAt) { dcBits += books.chromaACAndDC.bitLength(of: $0) }
        let minSharedBits = alignedBits(dcBits + 3 * tileCount * eob.minimumLength)
        let budget = (DL3DataBlock.maxTotalBytes - 3 - bodyHeaderSize) * 8

        var rowBits = SIMD2<Int>.zero
        var bitsAtCoefficient = Array(repeating: SIMD2<Int>.zero, count: 64)
        for index in 0..<tileCount {
            let tile = tileAt(index)
            let row = index / tileWidth
            for plane in 0..<3 {
                let book = plane == 0 ? books.yAC : books.chromaACAndDC
                let last = 63 - Int(tile.trailingZeros(in: plane))
                var runBits = 0
                for coefficient in 1..<(last + 1) {
                    let rank = Codec4HuffmanSet.zigZag(tile.coefficient(plane * 64 + coefficient))
                    runBits += book.bitLength(of: rank)
                    // Zeros are only written if the cutoff retains their following coefficient.
                    if rank != 0 || coefficient == last {
                        bitsAtCoefficient[coefficient][row] += runBits
                        rowBits[row] += runBits
                        runBits = 0
                    }
                }
            }
        }

        // The full group already failed. Check smaller cutoffs from largest to smallest
        // because EOB lengths (including luma inversion) can change at each cutoff.
        for cutoff in stride(from: 62, through: 1, by: -1) {
            rowBits &-= bitsAtCoefficient[cutoff + 1]
            let availableSharedBits = budget - alignedBits(rowBits[0]) - alignedBits(rowBits[1])
            guard availableSharedBits >= minSharedBits else { continue }
            var sharedBits = dcBits
            forEachEOBRank(maxAC: cutoff, tileAt: tileAt) { sharedBits += eob.bitLength(of: $0) }
            if alignedBits(sharedBits) <= availableSharedBits { return cutoff }
        }
        return 0
    }

    fileprivate static func planGroups(dirtyRects: [CGRect], width: Int, height: Int) -> [Codec4TileRect] {
        let groupWidth = tileWidth * 8
        let groupHeight = tileHeight * 8
        let columns = (width - 1) / groupWidth + 1
        let rows = (height - 1) / groupHeight + 1
        let groupCount = columns * rows

        func group(at index: Int) -> Codec4TileRect {
            Codec4TileRect(x: (index % columns) * tileWidth, y: (index / columns) * tileHeight,
                           width: tileWidth, height: tileHeight)
        }
        if dirtyRects.isEmpty { return (0..<groupCount).map(group(at:)) }

        var dirty = Array(repeating: UInt64(0), count: (groupCount + 63) / 64)
        for rect in dirtyRects where !rect.isEmpty {
            guard rect.minX.isFinite, rect.minY.isFinite, rect.maxX.isFinite, rect.maxY.isFinite else { continue }
            let left = max(0, rect.minX), right = min(CGFloat(width), rect.maxX)
            let top = max(0, rect.minY), bottom = min(CGFloat(height), rect.maxY)
            guard left < right, top < bottom else { continue }
            // A partial DRAM super-block write can corrupt the remaining groups in that block.
            let startX = (Int(left.rounded(.down)) & ~255) / groupWidth
            let endX = min(columns, ((Int(right.rounded(.up)) + 255) & ~255) / groupWidth)
            let startY = Int((top / CGFloat(groupHeight)).rounded(.down))
            let endY = Int((bottom / CGFloat(groupHeight)).rounded(.up))
            for row in startY..<endY {
                for index in (row * columns + startX)..<(row * columns + endX) {
                    dirty[index / 64] |= UInt64(1) << (index % 64)
                }
            }
        }

        var groups: [Codec4TileRect] = []
        for (wordIndex, word) in dirty.enumerated() {
            var bits = word
            while bits != 0 {
                groups.append(group(at: wordIndex * 64 + bits.trailingZeroBitCount))
                bits &= bits - 1
            }
        }
        return groups
    }
}

public enum Codec4CPUReference {
    public struct QuantizedTile: Equatable {
        /// All 64 coefficients of Y, then Cb, then Cr.
        public let coefficients: [Int16]
        /// Number of trailing AC zeros, in Y, Cb, Cr order.
        public let trailingZeros: [UInt8]

        public init(coefficients: [Int16], trailingZeros: [UInt8]) {
            precondition(coefficients.count == 192 && trailingZeros.count == 3)
            precondition(trailingZeros.allSatisfy { $0 <= 63 })
            self.coefficients = coefficients
            self.trailingZeros = trailingZeros
        }
    }

    public static func rct(b: UInt8, g: UInt8, r: UInt8) -> (y: Int16, cb: Int16, cr: Int16) {
        let b = Int16(b), g = Int16(g), r = Int16(r)
        return ((r + 2 * g + b) >> 2, b - g, r - g)
    }

    public static func inverseRCT(y: Int16, cb: Int16, cr: Int16) -> (b: UInt8, g: UInt8, r: UInt8) {
        let g = Int(y) - ((Int(cb) + Int(cr)) >> 2)
        return (UInt8(clamping: Int(cb) + g), UInt8(clamping: g), UInt8(clamping: Int(cr) + g))
    }

    /// Level-1 4×4 quadrant-major subband index for `(col, row)` in `0..3 × 0..3`.
    private static func level1Index(col: Int, row: Int) -> Int {
        ((col >> 1) & 1) | ((row >> 1) << 1) | ((col & 1) << 2) | ((row & 1) << 3)
    }

    /// Transform a row-major 8×8 RCT plane into DL-6950 subband-major Haar coefficients
    /// (HL horizontal first, LH vertical second, HH diagonal third, with quadrant-major ordering at Level 1).
    public static func forwardHaar(_ samples: [Int16]) -> [Int16] {
        precondition(samples.count == 64)
        var low = samples
        var coefficients = Array(repeating: Int16(0), count: 64)
        var size = 8
        while size > 1 {
            let half = size / 2
            let bandSize = half * half
            for row in 0..<half {
                for col in 0..<half {
                    let top = 2 * row * size + 2 * col
                    let leftLow = low[top] + low[top + size]
                    let rightLow = low[top + 1] + low[top + size + 1]
                    let leftHigh = low[top] - low[top + size]
                    let rightHigh = low[top + 1] - low[top + size + 1]
                    let i = row * half + col
                    let outIdx = half == 4 ? level1Index(col: col, row: row) : i
                    low[i] = leftLow + rightLow
                    coefficients[bandSize + outIdx] = leftLow - rightLow     // HL: horizontal (left - right)
                    coefficients[2 * bandSize + outIdx] = leftHigh + rightHigh // LH: vertical (top - bottom)
                    coefficients[3 * bandSize + outIdx] = leftHigh - rightHigh // HH: diagonal
                }
            }
            size = half
        }
        coefficients[0] = low[0]
        return coefficients
    }

    public static func inverseHaar(_ coefficients: [Int16]) -> [Int16] {
        precondition(coefficients.count == 64)
        var samples = Array(repeating: Int16(0), count: 64)
        samples[0] = coefficients[0]
        for half in [1, 2, 4] {
            let size = half * 2
            let bandSize = half * half
            // Expand the compact LL plane in place without overwriting unread samples.
            for row in (0..<half).reversed() {
                for col in (0..<half).reversed() {
                    let i = row * half + col
                    let outIdx = half == 4 ? level1Index(col: col, row: row) : i
                    let ll = Int(samples[i])
                    let hl = Int(coefficients[bandSize + outIdx])
                    let lh = Int(coefficients[2 * bandSize + outIdx])
                    let hh = Int(coefficients[3 * bandSize + outIdx])
                    let top = 2 * row * size + 2 * col
                    samples[top] = Int16((ll + lh + hl + hh) / 4)
                    samples[top + 1] = Int16((ll + lh - hl - hh) / 4)
                    samples[top + size] = Int16((ll - lh + hl - hh) / 4)
                    samples[top + size + 1] = Int16((ll - lh - hl + hh) / 4)
                }
            }
        }
        return samples
    }

    public static func quantize(
        _ coefficients: [Int16], table: Codec4QuantTable, isLuma: Bool
    ) -> (coefficients: [Int16], trailingZeros: UInt8) {
        precondition(coefficients.count == 64)
        var result = coefficients
        let zeros = quantizeInPlace(&result, divisors: isLuma ? table.lumaQ : table.chromaQ)
        return (result, zeros)
    }

    /// Encode a tightly packed 8×8 BGRA8 tile. Codec 4 carries only the color channels.
    public static func encodeBGRA8Tile(_ bgra: [UInt8], quantTable: Codec4QuantTable) -> QuantizedTile {
        precondition(bgra.count == 256)
        var y = Array(repeating: Int16(0), count: 64)
        var cb = y
        var cr = y
        for i in 0..<64 {
            (y[i], cb[i], cr[i]) = rct(b: bgra[4 * i], g: bgra[4 * i + 1], r: bgra[4 * i + 2])
        }
        var coefficients: [Int16] = []
        coefficients.reserveCapacity(192)
        var trailingZeros: [UInt8] = []
        trailingZeros.reserveCapacity(3)
        for (plane, divisors) in [(y, quantTable.lumaQ), (cb, quantTable.chromaQ), (cr, quantTable.chromaQ)] {
            var transformed = forwardHaar(plane)
            trailingZeros.append(quantizeInPlace(&transformed, divisors: divisors))
            coefficients.append(contentsOf: transformed)
        }
        return QuantizedTile(coefficients: coefficients, trailingZeros: trailingZeros)
    }

    /// Encode a tightly packed 8×8 BGRA8 tile using the Type-2 profile's quantization limits.
    public static func encodeType2BGRA8Tile(
        _ bgra: [UInt8], quantTable: Codec4QuantTable, profile: DL6950Type2Codec.Profile
    ) -> QuantizedTile {
        encodeBGRA8Tile(bgra, quantTable: profile.quantization(for: quantTable))
    }

    private static func quantizeInPlace(_ coefficients: inout [Int16], divisors: [UInt16]) -> UInt8 {
        var last = 0
        for i in coefficients.indices {
            let q = Int(divisors[Codec4QuantTable.bandByCoefficient[i]])
            let c = Int(coefficients[i])
            let magnitude = (abs(c) + q / 2) / q
            coefficients[i] = Int16(c < 0 ? -magnitude : magnitude)
            if magnitude != 0 { last = i }
        }
        return UInt8(63 - last)
    }

    static func serializeType2TileGroup(
        xPixel: UInt16, yPixel: UInt16, tiles: [QuantizedTile], quantTableId: UInt8, pixelFormat: UInt8 = 1
    ) -> DL3DataBlock {
        precondition(tiles.count == DL6950Type2Codec.tileCount)
        return DL6950Type2Codec.serialize(xPixel: xPixel, yPixel: yPixel, quantTableId: quantTableId,
                                         profile: .init(pixelFormat: pixelFormat), tileAt: { tiles[$0] })
    }

    /// Serialize row-major tiles using 16-bit tile-group offsets. The caller must
    /// supply a group small enough for those offsets (use the Metal encoder for packetization).
    public static func serializeTileGroup(
        widthBlocks: Int, heightBlocks: Int, tiles: [QuantizedTile], huffman: Codec4HuffmanSet, quantTableId: UInt8
    ) -> Data {
        precondition(widthBlocks > 0 && heightBlocks > 0 && tiles.count / widthBlocks == heightBlocks
                     && tiles.count.isMultiple(of: widthBlocks))
        guard let payload = serializeIfFits(
            width: widthBlocks, height: heightBlocks, huffman: huffman, quantTableId: quantTableId,
            byteLimit: Int(UInt16.max), tileAt: { row, col in tiles[row * widthBlocks + col] }
        ) else {
            preconditionFailure("Tile group exceeds the 16-bit size limit")
        }
        return payload
    }

    fileprivate static func serializeIfFits<Tile: Codec4TileReader>(
        width: Int, height: Int, huffman: Codec4HuffmanSet, quantTableId: UInt8, byteLimit: Int,
        tileAt: (Int, Int) -> Tile
    ) -> Data? {
        let eobY = huffman.codebook(for: .lumaEOB)
        let eobC = huffman.codebook(for: .chromaEOB)
        let dc = huffman.codebook(for: .dc)
        let headerBytes = (2 + height * 2 + 3) & ~3
        let minSharedBits = width * height * (eobY.minimumLength + 2 * eobC.minimumLength + 3 * dc.minimumLength)
        guard headerBytes + ((minSharedBits + 31) / 32) * 4 <= byteLimit else { return nil }

        var writer = DL3LSBBitWriter()
        var hasAC = false
        for row in 0..<height {
            for col in 0..<width {
                let tile = tileAt(row, col)
                let cr = tile.trailingZeros(in: 2)
                let cb = tile.trailingZeros(in: 1)
                let y = tile.trailingZeros(in: 0)
                eobC.encodeSymbol(UInt16(cr), to: &writer)
                eobC.encodeSymbol(UInt16(cb), to: &writer)
                eobY.encodeSymbol(UInt16(y), to: &writer)
                hasAC = hasAC || cr < 63 || cb < 63 || y < 63
            }
        }

        var prevY: Int16 = 0, prevCb: Int16 = 0, prevCr: Int16 = 0
        for row in 0..<height {
            for col in 0..<width {
                let tile = tileAt(row, col)
                let cr = tile.coefficient(128), cb = tile.coefficient(64), y = tile.coefficient(0)
                dc.encodeSymbol(Codec4HuffmanSet.zigZag(cr &- prevCr), to: &writer)
                dc.encodeSymbol(Codec4HuffmanSet.zigZag(cb &- prevCb), to: &writer)
                dc.encodeSymbol(Codec4HuffmanSet.zigZag(y &- prevY), to: &writer)
                (prevCr, prevCb, prevY) = (cr, cb, y)
            }
        }
        let shared = writer.finishAligned16()
        let acStart = headerBytes + ((shared.count + 3) & ~3)
        guard acStart <= byteLimit else { return nil }

        var payload = Data(count: headerBytes)
        payload[0] = 0x40
        payload[1] = ((quantTableId & 3) << 4) | (hasAC ? 1 : 0)
        payload.append(shared)
        if payload.count < acStart { payload.append(contentsOf: [0, 0]) }

        let acY = huffman.codebook(for: .lumaAC)
        let acC = huffman.codebook(for: .chromaAC)
        for row in 0..<height {
            let offset = 2 + row * 2
            payload[offset] = UInt8(truncatingIfNeeded: payload.count)
            payload[offset + 1] = UInt8(truncatingIfNeeded: payload.count >> 8)
            guard hasAC else { continue }

            var rowWriter = DL3LSBBitWriter()
            var rowBits = 0
            let availableBits = ((byteLimit - payload.count) & ~1) * 8
            for col in 0..<width {
                let tile = tileAt(row, col)
                for plane in (0..<3).reversed() {
                    let last = 63 - Int(tile.trailingZeros(in: plane))
                    let codebook = plane == 0 ? acY : acC
                    let base = 64 * plane
                    for i in 0..<last {
                        rowBits += codebook.encodeSymbol(
                            Codec4HuffmanSet.zigZag(tile.coefficient(base + i + 1)), to: &rowWriter
                        )
                    }
                }
                guard rowBits <= availableBits else { return nil }
            }
            payload.append(rowWriter.finishAligned16())
        }
        return payload
    }
}

extension Codec4CPUReference.QuantizedTile: Codec4TileReader {
    fileprivate func coefficient(_ index: Int) -> Int16 { coefficients[index] }
    fileprivate func trailingZeros(in plane: Int) -> UInt8 { trailingZeros[plane] }
}

public final class MetalCodec4Encoder {
    public enum Failure: Error {
        case commandQueueUnavailable
        case kernelUnavailable
        case incompatibleTexture
        case invalidTileRect(Codec4TileRect)
        case bufferAllocationFailed
        case commandEncoderUnavailable
        case commandFailed(MTLCommandBufferStatus, underlying: Error?)
    }

    private struct TileCoord {
        let tx: UInt32
        let ty: UInt32
    }

    private struct Buffers {
        let capacity: Int
        let coordinates: MTLBuffer
        let output: MTLBuffer
    }

    private final class Slot {
        let lock = NSLock()
        var buffers: Buffers?
    }

    struct TileBuffer {
        struct Tile: Codec4TileReader {
            let address: UnsafeRawPointer

            func coefficient(_ index: Int) -> Int16 {
                address.load(fromByteOffset: index * 2, as: Int16.self)
            }

            func trailingZeros(in plane: Int) -> UInt8 {
                address.load(fromByteOffset: 384 + plane, as: UInt8.self)
            }
        }

        static let tileStride = 388 // 384 coefficient bytes, 3 EOB bytes, 1 byte padding.
        let storage: UnsafeRawBufferPointer
        var count: Int { storage.count / Self.tileStride }

        subscript(index: Int) -> Tile {
            Tile(address: storage.baseAddress!.advanced(by: index * Self.tileStride))
        }
    }

    public let quantTable: Codec4QuantTable
    private let huffman = Codec4HuffmanSet()
    private let device: MTLDevice
    private let pipeline: MTLComputePipelineState
    private let commandQueue: MTLCommandQueue
    private let quantParams: MTLBuffer
    private let slot = Slot()
    private var type2QuantParams: (profile: DL6950Type2Codec.Profile, buffer: MTLBuffer)?

    public init(device: MTLDevice, quantTable: Codec4QuantTable = .balanced) throws {
        self.device = device
        self.quantTable = quantTable
        guard let commandQueue = device.makeCommandQueue() else { throw Failure.commandQueueUnavailable }
        self.commandQueue = commandQueue

        let library: MTLLibrary
        if let url = Bundle.main.url(forResource: "MacLinkShaders", withExtension: "metallib"),
           let precompiled = try? device.makeLibrary(URL: url) {
            library = precompiled
        } else {
            let options = MTLCompileOptions()
            options.fastMathEnabled = false
            library = try device.makeLibrary(source: Self.shaderSource, options: options)
        }
        guard let kernel = library.makeFunction(name: "codec4_haar_quantize") else { throw Failure.kernelUnavailable }
        pipeline = try device.makeComputePipelineState(function: kernel)
        quantParams = try Self.makeQuantParams(device: device, quantTable: quantTable)
    }

    private static func makeQuantParams(device: MTLDevice, quantTable: Codec4QuantTable) throws -> MTLBuffer {
        guard let params = quantTable.reciprocalTableFloats().withUnsafeBufferPointer({ values in
            device.makeBuffer(bytes: values.baseAddress!, length: values.count * MemoryLayout<Float>.stride,
                              options: .storageModeShared)
        }) else { throw Failure.bufferAllocationFailed }
        return params
    }

    public func buildStreamInitBlocks(width: UInt16, height: UInt16, strideBytes: UInt16) -> [DL3DataBlock] {
        [
            .decoderInit(version: 0x0208),
            .streamConfig(width: width, height: height, strideBytes: strideBytes),
            .tileConfig(),
            quantTable.toDL3QuantBlock(),
        ] + huffman.toDL3HuffmanBlocks()
    }

    public func buildType2InitBlocks(
        width: UInt16, height: UInt16, strideBytes: UInt16, pixelFormat: UInt8 = 1
    ) -> [DL3DataBlock] {
        DL6950Type2Codec.buildInitBlocks(width: width, height: height, strideBytes: strideBytes,
                                        pixelFormat: pixelFormat, quantTable: quantTable)
    }

    /// Positions 64×16 groups after expanding damage to 256-pixel horizontal
    /// boundaries, clamping overhang to the frame edge. Empty damage means the entire frame.
    /// Use the same `pixelFormat` as when generating the stream's init blocks.
    public func encodeType2DirtyBlocks(
        texture: MTLTexture, dirtyRects: [CGRect], width: Int, height: Int, pixelFormat: UInt8 = 1
    ) throws -> [DL3DataBlock] {
        guard width > 0, height > 0 else { return [] }
        guard width <= texture.width, height <= texture.height,
              width <= Int(UInt16.max), height <= Int(UInt16.max) else { throw Failure.incompatibleTexture }
        let groups = DL6950Type2Codec.planGroups(dirtyRects: dirtyRects, width: width, height: height)
        let profile = DL6950Type2Codec.Profile(pixelFormat: pixelFormat)
        let tableId = quantTable.tableId
        return try withQuantizedTiles(groups, from: texture, width: width, height: height, profile: profile) { tiles in
            if groups.count < 64 {
                var blocks: [DL3DataBlock] = []
                blocks.reserveCapacity(groups.count)
                for (index, group) in groups.enumerated() {
                    let first = index * DL6950Type2Codec.tileCount
                    blocks.append(DL6950Type2Codec.serialize(
                        xPixel: UInt16(group.x * 8), yPixel: UInt16(group.y * 8), quantTableId: tableId,
                        profile: profile, tileAt: { tiles[first + $0] }
                    ))
                }
                return blocks
            }

            let chunkCount = min(6, max(2, groups.count / 32))
            var chunkResults = Array<[DL3DataBlock]>(repeating: [], count: chunkCount)
            chunkResults.withUnsafeMutableBufferPointer { out in
                DispatchQueue.concurrentPerform(iterations: chunkCount) { chunk in
                    let start = chunk * groups.count / chunkCount
                    let end = (chunk + 1) * groups.count / chunkCount
                    var local: [DL3DataBlock] = []
                    local.reserveCapacity(end - start)
                    for index in start..<end {
                        let group = groups[index]
                        let first = index * DL6950Type2Codec.tileCount
                        local.append(DL6950Type2Codec.serialize(
                            xPixel: UInt16(group.x * 8), yPixel: UInt16(group.y * 8), quantTableId: tableId,
                            profile: profile, tileAt: { tiles[first + $0] }
                        ))
                    }
                    out[chunk] = local
                }
            }
            var blocks: [DL3DataBlock] = []
            blocks.reserveCapacity(groups.count)
            for chunk in chunkResults {
                blocks.append(contentsOf: chunk)
            }
            return blocks
        }
    }

    /// Encodes dirty Type-2 tile groups directly into coalesced `DL3DataBlock` wire slabs,
    /// each `<= maxPayloadBytes`, with zero intermediate per-group `Data` allocations.
    public func encodeType2CoalescedPayloads(
        texture: MTLTexture,
        dirtyRects: [CGRect],
        width: Int,
        height: Int,
        pixelFormat: UInt8 = 1,
        maxPayloadBytes: Int = 4064
    ) throws -> [Data] {
        guard width > 0, height > 0 else { return [] }
        guard width <= texture.width, height <= texture.height,
              width <= Int(UInt16.max), height <= Int(UInt16.max) else { throw Failure.incompatibleTexture }
        let groups = DL6950Type2Codec.planGroups(dirtyRects: dirtyRects, width: width, height: height)
        guard !groups.isEmpty else { return [] }
        let profile = DL6950Type2Codec.Profile(pixelFormat: pixelFormat)
        let tableId = quantTable.tableId
        return try withQuantizedTiles(groups, from: texture, width: width, height: height, profile: profile) { tiles in
            if groups.count < 64 {
                return DL6950Type2Codec.serializeSliceIntoSlabs(
                    groups: groups, range: 0..<groups.count, tiles: tiles,
                    quantTableId: tableId, profile: profile, maxPayloadBytes: maxPayloadBytes
                )
            }

            let chunkCount = min(6, max(2, groups.count / 32))
            var chunkSlabs = Array<[Data]>(repeating: [], count: chunkCount)
            chunkSlabs.withUnsafeMutableBufferPointer { out in
                DispatchQueue.concurrentPerform(iterations: chunkCount) { chunk in
                    let start = chunk * groups.count / chunkCount
                    let end = (chunk + 1) * groups.count / chunkCount
                    out[chunk] = DL6950Type2Codec.serializeSliceIntoSlabs(
                        groups: groups, range: start..<end, tiles: tiles,
                        quantTableId: tableId, profile: profile, maxPayloadBytes: maxPayloadBytes
                    )
                }
            }
            var slabs: [Data] = []
            slabs.reserveCapacity(chunkSlabs.reduce(0) { $0 + $1.count })
            for chunk in chunkSlabs {
                slabs.append(contentsOf: chunk)
            }
            return slabs
        }
    }

    public func encodeTileRects(_ rects: [Codec4TileRect], from texture: MTLTexture) throws -> [Codec4TileGroupPacket] {
        precondition(quantTable.tableId < 4, "Codec 4 tile groups address quant tables 0 through 3")
        return try withQuantizedTiles(rects, from: texture) { tiles in
            var packets: [Codec4TileGroupPacket] = []
            var firstTile = 0
            for rect in rects {
                appendPackets(rect, firstTile: firstTile, stride: rect.width, tiles: tiles, to: &packets)
                firstTile += rect.width * rect.height
            }
            return packets
        }
    }

    // The shared readback remains valid only during consume. No pixel readback,
    // coefficient copies, or per-tile array allocation are needed to make packets.
    func withQuantizedTiles<Result>(
        _ rects: [Codec4TileRect], from texture: MTLTexture, _ consume: (TileBuffer) throws -> Result
    ) throws -> Result {
        try withQuantizedTiles(rects, from: texture, width: texture.width, height: texture.height, profile: nil, consume)
    }

    private func withQuantizedTiles<Result>(
        _ rects: [Codec4TileRect], from texture: MTLTexture, width: Int, height: Int,
        profile: DL6950Type2Codec.Profile?, _ consume: (TileBuffer) throws -> Result
    ) throws -> Result {
        if rects.isEmpty {
            return try consume(TileBuffer(storage: UnsafeRawBufferPointer(start: nil, count: 0)))
        }
        guard texture.device === device, texture.pixelFormat == .bgra8Unorm, texture.textureType == .type2D else {
            throw Failure.incompatibleTexture
        }
        let tilesPerGroupX = profile == nil ? 1 : DL6950Type2Codec.tileWidth
        let tilesPerGroupY = profile == nil ? 1 : DL6950Type2Codec.tileHeight
        let columns = ((width - 1) / (8 * tilesPerGroupX) + 1) * tilesPerGroupX
        let rows = ((height - 1) / (8 * tilesPerGroupY) + 1) * tilesPerGroupY
        let maxCapacity = device.maxBufferLength / TileBuffer.tileStride
        var tileCount = 0
        for rect in rects {
            guard rect.x >= 0, rect.y >= 0, rect.width > 0, rect.height > 0,
                  rect.x <= columns - rect.width, rect.y <= rows - rect.height else {
                throw Failure.invalidTileRect(rect)
            }
            let count = rect.width * rect.height
            guard count <= maxCapacity - tileCount else { throw Failure.bufferAllocationFailed }
            tileCount += count
        }

        slot.lock.lock()
        defer { slot.lock.unlock() }

        let params: MTLBuffer
        if let profile {
            if let cached = type2QuantParams, cached.profile == profile {
                params = cached.buffer
            } else {
                params = try Self.makeQuantParams(device: device, quantTable: profile.quantization(for: quantTable))
                type2QuantParams = (profile, params)
            }
        } else {
            params = quantParams
        }

        let buffers: Buffers
        if let existing = slot.buffers, existing.capacity >= tileCount {
            buffers = existing
        } else {
            let capacity = max(tileCount, slot.buffers?.capacity ?? 0)
            guard let coordinates = device.makeBuffer(length: capacity * MemoryLayout<TileCoord>.stride,
                                                       options: .storageModeShared),
                  let output = device.makeBuffer(length: capacity * TileBuffer.tileStride, options: .storageModeShared)
            else { throw Failure.bufferAllocationFailed }
            buffers = Buffers(capacity: capacity, coordinates: coordinates, output: output)
            slot.buffers = buffers
        }

        let coords = buffers.coordinates.contents().bindMemory(to: TileCoord.self, capacity: buffers.capacity)
        var i = 0
        for rect in rects {
            for y in rect.y..<(rect.y + rect.height) {
                for x in rect.x..<(rect.x + rect.width) {
                    coords[i] = TileCoord(tx: UInt32(x), ty: UInt32(y))
                    i += 1
                }
            }
        }
        guard let command = commandQueue.makeCommandBuffer(), let encoder = command.makeComputeCommandEncoder() else {
            throw Failure.commandEncoderUnavailable
        }
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(texture, index: 0)
        encoder.setBuffer(buffers.coordinates, offset: 0, index: 0)
        encoder.setBuffer(params, offset: 0, index: 1)
        encoder.setBuffer(buffers.output, offset: 0, index: 2)
        var edge = SIMD2(UInt32(width - 1), UInt32(height - 1))
        encoder.setBytes(&edge, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 3)
        let threadsPerGroup = min(tileCount, min(128, pipeline.maxTotalThreadsPerThreadgroup))
        encoder.dispatchThreads(
            MTLSize(width: tileCount, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: threadsPerGroup, height: 1, depth: 1)
        )
        encoder.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else { throw Failure.commandFailed(command.status, underlying: command.error) }
        return try consume(TileBuffer(storage: UnsafeRawBufferPointer(
            start: buffers.output.contents(), count: tileCount * TileBuffer.tileStride
        )))
    }

    private func appendPackets(
        _ rect: Codec4TileRect, firstTile: Int, stride: Int, tiles: TileBuffer, to packets: inout [Codec4TileGroupPacket]
    ) {
        if let payload = Codec4CPUReference.serializeIfFits(
            width: rect.width, height: rect.height, huffman: huffman, quantTableId: quantTable.tableId,
            byteLimit: DL3DataBlock.maxTotalBytes - 10,
            tileAt: { row, col in tiles[firstTile + row * stride + col] }
        ) {
            packets.append(Codec4TileGroupPacket(rect: rect, payload: payload))
            return
        }
        // The largest possible single tile is under 500 bytes. Subdivide without
        // submitting more GPU work; each subgroup starts a new DC predictor.
        if rect.height > 1 && rect.height >= rect.width {
            let top = rect.height / 2
            appendPackets(.init(x: rect.x, y: rect.y, width: rect.width, height: top),
                          firstTile: firstTile, stride: stride, tiles: tiles, to: &packets)
            appendPackets(.init(x: rect.x, y: rect.y + top, width: rect.width, height: rect.height - top),
                          firstTile: firstTile + top * stride, stride: stride, tiles: tiles, to: &packets)
        } else {
            let left = rect.width / 2
            appendPackets(.init(x: rect.x, y: rect.y, width: left, height: rect.height),
                          firstTile: firstTile, stride: stride, tiles: tiles, to: &packets)
            appendPackets(.init(x: rect.x + left, y: rect.y, width: rect.width - left, height: rect.height),
                          firstTile: firstTile + left, stride: stride, tiles: tiles, to: &packets)
        }
    }

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct TileCoord { uint tx, ty; };
    struct QuantParams { float reciprocals[20]; };
    struct TileResult { short coeff[3][64]; uchar trailingZeros[3]; };
    static_assert(sizeof(TileResult) == \(TileBuffer.tileStride), "TileResult layout");
    constant uchar bandOf[64] = { \(Codec4QuantTable.bandByCoefficient.map(String.init).joined(separator: ", ")) };

    inline short3 rct(texture2d<float, access::read> input, uint2 position) {
        // A BGRA8Unorm texture returns logical RGBA components, not byte order.
        int3 rgb = int3(round(input.read(position).rgb * 255.0f));
        return short3((rgb.r + 2 * rgb.g + rgb.b) >> 2, rgb.b - rgb.g, rgb.r - rgb.g);
    }

    // Subband layout: band 1 = HL (horizontal: left - right), band 2 = LH (vertical: top - bottom), band 3 = HH.
    struct Wavelet { short3 ll, hl, lh, hh; };

    inline Wavelet haar(short3 a, short3 b, short3 c, short3 d) {
        short3 leftLow = a + c, rightLow = b + d;
        short3 leftHigh = a - c, rightHigh = b - d;
        return { leftLow + rightLow, leftLow - rightLow, leftHigh + rightHigh, leftHigh - rightHigh };
    }

    inline void writeCoeff(device TileResult& result, constant QuantParams& params,
                           thread uint3& last, uint index, short3 values) {
        uint band = bandOf[index];
        for (uint plane = 0; plane < 3; ++plane) {
            float invQ = params.reciprocals[band + (plane == 0 ? 0 : 10)];
            // Bias the reciprocal up by one ULP so exact halves never round down.
            // For 16-bit magnitudes the error is < 0.02/Q, while a non-tie is
            // at least 0.5/Q from a rounding boundary.
            invQ = as_type<float>(as_type<uint>(invQ) + 1u);
            int c = values[plane];
            int magnitude = int(float(abs(c)) * invQ + 0.5f);
            result.coeff[plane][index] = short(c < 0 ? -magnitude : magnitude);
            if (magnitude != 0) last[plane] = max(last[plane], index);
        }
    }

    inline void writeDetail(device TileResult& result, constant QuantParams& params,
                            thread uint3& last, uint bandSize, uint i, Wavelet w) {
        writeCoeff(result, params, last, bandSize + i, w.hl);
        writeCoeff(result, params, last, 2 * bandSize + i, w.lh);
        writeCoeff(result, params, last, 3 * bandSize + i, w.hh);
    }

    kernel void codec4_haar_quantize(texture2d<float, access::read> input [[texture(0)]],
                                     device const TileCoord* coords [[buffer(0)]],
                                     constant QuantParams& params [[buffer(1)]],
                                     device TileResult* results [[buffer(2)]],
                                     constant uint2& edge [[buffer(3)]],
                                     uint tile [[thread_position_in_grid]]) {
        uint2 origin = uint2(coords[tile].tx, coords[tile].ty) * 8;
        device TileResult& result = results[tile];
        uint3 last = uint3(0);
        short3 ll1[16];
        for (uint y = 0; y < 4; ++y) {
            for (uint x = 0; x < 4; ++x) {
                uint2 p = origin + 2 * uint2(x, y);
                // Repeat edge pixels in a partial tile without staging a padded image.
                Wavelet w = haar(rct(input, min(p, edge)),
                                 rct(input, min(p + uint2(1, 0), edge)),
                                 rct(input, min(p + uint2(0, 1), edge)),
                                 rct(input, min(p + uint2(1, 1), edge)));
                uint i = y * 4 + x;
                ll1[i] = w.ll;
                uint l1Idx = ((x >> 1) & 1u) | ((y >> 1) << 1) | ((x & 1u) << 2) | ((y & 1u) << 3);
                writeDetail(result, params, last, 16, l1Idx, w);
            }
        }

        short3 ll2[4];
        for (uint y = 0; y < 2; ++y) {
            for (uint x = 0; x < 2; ++x) {
                uint p = y * 8 + x * 2;
                Wavelet w = haar(ll1[p], ll1[p + 1], ll1[p + 4], ll1[p + 5]);
                uint i = y * 2 + x;
                ll2[i] = w.ll;
                writeDetail(result, params, last, 4, i, w);
            }
        }

        Wavelet w = haar(ll2[0], ll2[1], ll2[2], ll2[3]);
        writeDetail(result, params, last, 1, 0, w);
        writeCoeff(result, params, last, 0, w.ll);
        for (uint p = 0; p < 3; ++p) result.trailingZeros[p] = uchar(63 - last[p]);
    }
    """
}
