import Foundation

/// DL3 video command block opcodes written inside `DataBlock` frames on video bulk pipes
/// (`ch 0 -> EP 0x08`, `ch 1 -> EP 0x0b`, `ch 10 -> EP 0x0a`, `ch 11 -> EP 0x0c`).
public enum DL3VideoBlockOpcode: UInt8, Equatable {
    case clearTileGroup = 0x01     // Clear/zero tile group
    case rawRect = 0x03            // Uncompressed pixel blit
    case blitTileGroup = 0x04      // Blit tile group / bind framebuffer addresses
    case presentFrame = 0x05       // Commit/present IFB frame
    case tileConfig = 0x07         // Tile scaling/config
    case decoderInit = 0x08        // Decoder initialization/version
    case huffmanCounts = 0x09      // Raw Huffman code-length counts
    case quantTable = 0x0a         // Quantization matrix
    case streamConfig = 0x0b       // Stream geometry and codec configuration
    case frameSync = 0x0c          // Frame sync / fence
    case huffmanPackedTable = 0x0d // Packed canonical Huffman table
    case codec4TileGroup = 0x40    // Type-2 or Codec 4 tile group
    case storeBlock = 0x80         // IFB VRAM store block
    case execIFB = 0x81            // Execute IFB command
    case ifbFence = 0x82           // IFB fence

    /// Whether this block routes on the priority-3 (`channelId | 0x10`) config sub-channel.
    public var usesConfigSubchannel: Bool {
        switch self {
        case .tileConfig, .decoderInit, .huffmanCounts, .quantTable, .streamConfig, .huffmanPackedTable:
            return true
        case .clearTileGroup, .rawRect, .blitTileGroup, .presentFrame, .frameSync, .codec4TileGroup, .storeBlock, .execIFB, .ifbFence:
            return false
        }
    }
}

/// DL3 `DataBlock` wire frame:
/// - `[0..1]` `uint16_t length` = `totalBytes - 2` (max total `0xf64` = 3940 bytes)
/// - `[2]`    `uint8_t opcode`
/// - `[3..]`  command body
public struct DL3DataBlock: Equatable {
    public static let maxTotalBytes = 0x0f64 // 3940 bytes

    public let opcode: DL3VideoBlockOpcode
    public let body: Data

    public init(opcode: DL3VideoBlockOpcode, body: Data) {
        self.opcode = opcode
        self.body = body
    }

    public func encode() -> Data {
        let total = 3 + body.count
        precondition(total <= Self.maxTotalBytes, "DL3DataBlock exceeds maxTotalBytes (3940): got \(total)")
        let lengthField = UInt16(total - 2)
        var out = Data(count: total)
        out[0] = UInt8(lengthField & 0xff)
        out[1] = UInt8((lengthField >> 8) & 0xff)
        out[2] = opcode.rawValue
        if !body.isEmpty {
            out.replaceSubrange(3..<total, with: body)
        }
        return out
    }

    /// Tile/subsampling config block (`0x07`):
    /// `[0x07, enabled(u8), scaleX(u8), scaleY(u8), 0x07, 0x00]`.
    public static func tileConfig(enabled: Bool = false, scaleX: UInt8 = 1, scaleY: UInt8 = 1) -> DL3DataBlock {
        DL3DataBlock(
            opcode: .tileConfig,
            body: Data([enabled ? 1 : 0, scaleX, scaleY, 0x07, 0x00])
        )
    }

    /// Decoder init/version block (`0x08`): `[0x08, verLo, verHi, 0x00]`.
    public static func decoderInit(version: UInt16 = 0x0304) -> DL3DataBlock {
        DL3DataBlock(
            opcode: .decoderInit,
            body: Data([UInt8(version & 0xff), UInt8((version >> 8) & 0xff), 0x00])
        )
    }

    /// Quantization matrix upload (`0x0a`):
    /// `[0x0a, tableId(u8), crACTableId(u16), cbACTableId(u16), yACTableId(u16), 12*(Cr,Cb,Y)(u16), flags(u16)]`.
    /// AC table IDs are `(1, 1, 0)` for Type-2 and `(7, 7, 6)` for Codec 4.
    public static func quantTable(
        tableId: UInt8,
        yACTableId: UInt16 = 6,
        cbACTableId: UInt16 = 7,
        crACTableId: UInt16 = 7,
        qDCY: UInt16 = 1,
        qDCCb: UInt16 = 1,
        qDCCr: UInt16 = 1,
        acY: [UInt16] = Array(repeating: 1, count: 12),
        acCb: [UInt16] = Array(repeating: 1, count: 12),
        acCr: [UInt16] = Array(repeating: 1, count: 12),
        flags: UInt16 = 0
    ) -> DL3DataBlock {
        var body = Data(count: 81)
        body[0] = tableId
        putU16LE(crACTableId, into: &body, at: 1)
        putU16LE(cbACTableId, into: &body, at: 3)
        putU16LE(yACTableId, into: &body, at: 5)
        for band in 0..<12 {
            let base = 7 + band * 6
            let crVal = (band == 0 && qDCCr != 1) ? qDCCr : (band < acCr.count ? acCr[band] : 1)
            let cbVal = (band == 0 && qDCCb != 1) ? qDCCb : (band < acCb.count ? acCb[band] : 1)
            let yVal  = (band == 0 && qDCY  != 1) ? qDCY  : (band < acY.count  ? acY[band]  : 1)
            putU16LE(crVal, into: &body, at: base)
            putU16LE(cbVal, into: &body, at: base + 2)
            putU16LE(yVal,  into: &body, at: base + 4)
        }
        putU16LE(flags, into: &body, at: 79)
        return DL3DataBlock(opcode: .quantTable, body: body)
    }

    /// Stream / frame geometry, pixel format, byte stride, and Huffman table binding (`0x0b`).
    /// - `pixelFormat`: `1` = `NM32` (4 bytes/pixel); also accepts formats `2` and `3`.
    ///   Written at body `[5]` and `[13]`.
    /// - `strideBytes`: `bpp * align128(width)` (e.g. `4 * 3456 = 13824`), written at `[11..12]` and `[19..20]`
    public static func streamConfig(
        width: UInt16,
        height: UInt16,
        strideBytes: UInt16,
        pixelFormat: UInt8 = 1,
        codec4: Bool = true
    ) -> DL3DataBlock {
        var body = Data(count: 23)
        // Huffman table IDs: Type-2 uses [0x03, 0x04, 0x02, 0x02]; Codec 4 uses [0x09, 0x0a, 0x08, 0x08] (EOB 9/10, DC 8/8).
        if codec4 {
            body[0] = 0x09
            body[1] = 0x0a
            body[2] = 0x08
            body[3] = 0x08
        } else {
            body[0] = 0x03
            body[1] = 0x04
            body[2] = 0x02
            body[3] = 0x02
        }
        body[4] = 0
        body[5] = pixelFormat
        body[6] = 0
        putU16LE(width, into: &body, at: 7)
        putU16LE(height, into: &body, at: 9)
        putU16LE(strideBytes, into: &body, at: 11)
        body[13] = pixelFormat
        body[14] = 0
        putU16LE(width, into: &body, at: 15)
        putU16LE(height, into: &body, at: 17)
        putU16LE(strideBytes, into: &body, at: 19)
        body[21] = 0
        body[22] = codec4 ? 0x02 : 0x00
        return DL3DataBlock(opcode: .streamConfig, body: body)
    }

    /// Raw uncompressed pixel rectangle blit (`0x03`):
    /// - `pixelFormat = 0x01` (`NM32`, 4 bytes/pixel)
    /// - `[3]` format, `[4..5]` x, `[6..7]` y, `[8..9]` width, `[10..11]` height, `[12..]` raw pixels.
    public static func rawRect(
        posX: UInt16,
        posY: UInt16,
        width: UInt16,
        height: UInt16,
        pixelFormat: UInt8 = 0x01,
        pixels: Data
    ) -> DL3DataBlock {
        var body = Data(count: 9 + pixels.count)
        body[0] = pixelFormat
        putU16LE(posX, into: &body, at: 1)
        putU16LE(posY, into: &body, at: 3)
        putU16LE(width, into: &body, at: 5)
        putU16LE(height, into: &body, at: 7)
        if !pixels.isEmpty {
            body.replaceSubrange(9..<(9 + pixels.count), with: pixels)
        }
        return DL3DataBlock(opcode: .rawRect, body: body)
    }

    /// Present / Commit IFB frame block (`0x05`):
    /// `[0x05, flags(u8), ifbAddress(u32), param(u8), frameSeq(u8)]`.
    public static func presentFrame(
        ifbAddress: UInt32 = 0,
        flags: UInt8 = 0,
        param: UInt8 = 0,
        frameSeq: UInt8 = 1
    ) -> DL3DataBlock {
        var body = Data(count: 7)
        body[0] = flags
        appendU32LE(ifbAddress, into: &body, at: 1)
        body[5] = param
        body[6] = frameSeq
        return DL3DataBlock(opcode: .presentFrame, body: body)
    }

    /// Frame Sync / Fence block (`0x0c`): `[0x0c, 0x00, uint16 frameId]`.
    public static func frameSync(frameId: UInt16) -> DL3DataBlock {
        var body = Data(count: 3)
        body[0] = 0x00
        body[1] = UInt8(frameId & 0xff)
        body[2] = UInt8((frameId >> 8) & 0xff)
        return DL3DataBlock(opcode: .frameSync, body: body)
    }

    /// Decode / Blit Tile Group reference (`0x04`):
    /// `[0x04, flags, uint32 ifbAddress, uint32 tileParam]`.
    public static func blitTileGroup(flags: UInt8, ifbAddress: UInt32, tileParam: UInt32) -> DL3DataBlock {
        var body = Data(count: 9)
        body[0] = flags
        appendU32LE(ifbAddress, into: &body, at: 1)
        appendU32LE(tileParam, into: &body, at: 5)
        return DL3DataBlock(opcode: .blitTileGroup, body: body)
    }

    /// IFB Store Block (`0x80`):
    /// Writes a 4-byte-aligned payload (such as a `0x40` Tile Group) into the DL-6950's IFB VRAM heap.
    /// Wire layout inside `DataBlock`:
    /// - `[2]`    `0x80`
    /// - `[3]`    `0x00`
    /// - `[4..7]` `uint32_t ifbAddress` (4-byte aligned)
    /// - `[8..9]` `uint16_t (alignedLength - 2)` where `alignedLength` includes the 2-byte length slot
    /// - `[10..]` 4-byte-aligned payload bytes
    public static func storeBlock(ifbAddress: UInt32, payload: Data) -> DL3DataBlock {
        let rawWithLen = payload.count + 2
        let alignedWithLen = (rawWithLen + 3) & ~3
        let paddedPayloadLen = alignedWithLen - 2
        var body = Data(count: 1 + 4 + 2 + paddedPayloadLen)
        body[0] = 0x00
        appendU32LE(ifbAddress & ~3, into: &body, at: 1)
        let storedLen = UInt16(alignedWithLen - 2)
        body[5] = UInt8(storedLen & 0xff)
        body[6] = UInt8((storedLen >> 8) & 0xff)
        if !payload.isEmpty {
            body.replaceSubrange(7..<(7 + payload.count), with: payload)
        }
        return DL3DataBlock(opcode: .storeBlock, body: body)
    }

    /// Upload canonical Huffman decoder table (`0x0d`).
    /// The two arrays are consecutive on the wire: table ID, 24 LE32 limits, 24 LE32 base offsets.
    public static func huffmanPackedTable(tableId: UInt8, lengthCounts: [UInt16]) -> DL3DataBlock {
        let pairs = DL3CanonicalHuffmanTable.packHardwareDecodeTable(lengthCounts: lengthCounts)
        let limitsOffset = 1
        let basesOffset = limitsOffset + pairs.count * 4
        var body = Data(count: basesOffset + pairs.count * 4)
        body[0] = tableId
        for (idx, pair) in pairs.enumerated() {
            appendU32LE(pair.limit, into: &body, at: limitsOffset + idx * 4)
            appendU32LE(pair.baseOffset, into: &body, at: basesOffset + idx * 4)
        }
        return DL3DataBlock(opcode: .huffmanPackedTable, body: body)
    }

    /// Upload raw Huffman code-length counts (`0x09`).
    public static func huffmanCounts(tableId: UInt8, lengthCounts: [UInt16]) -> DL3DataBlock {
        var body = Data(count: 3 + lengthCounts.count * 2)
        body[0] = tableId
        body[1] = UInt8(lengthCounts.count & 0xff)
        body[2] = 0x00
        for (idx, count) in lengthCounts.enumerated() {
            body[3 + idx * 2] = UInt8(count & 0xff)
            body[3 + idx * 2 + 1] = UInt8((count >> 8) & 0xff)
        }
        return DL3DataBlock(opcode: .huffmanCounts, body: body)
    }
}

/// 20-byte (`0x14`) Frame Section Packet.
public struct DL3FrameSectionPacket: Equatable {
    public static let byteSize = 20

    public var flags: UInt8
    public var sectionIndex: UInt8
    public var tileLeft: UInt8
    public var tileTop: UInt8
    public var tileRight: UInt8
    public var tileBottom: UInt8
    public var ifbPointer: UInt32
    public var frameTag: UInt32

    public init(
        pixelX: Int,
        pixelY: Int,
        pixelWidth: Int,
        pixelHeight: Int,
        sectionIndex: UInt8,
        isFirst: Bool,
        hasNext: Bool,
        highFlags: UInt8 = 0,
        ifbPointer: UInt32 = 0,
        frameTag: UInt32 = 0
    ) {
        var flagBits = highFlags & 0xe0
        if hasNext { flagBits |= 0x10 }
        if isFirst { flagBits |= 0x04 }
        self.flags = flagBits
        self.sectionIndex = sectionIndex
        self.tileLeft = UInt8((pixelX >> 4) & 0xff)
        self.tileTop = UInt8((pixelY >> 4) & 0xff)
        self.tileRight = UInt8(((pixelX + pixelWidth + 15) >> 4) & 0xff)
        self.tileBottom = UInt8(((pixelY + pixelHeight + 15) >> 4) & 0xff)
        self.ifbPointer = ifbPointer
        self.frameTag = frameTag
    }

    public func encode() -> Data {
        var out = Data(count: Self.byteSize)
        out[4] = flags
        out[5] = sectionIndex
        out[8] = tileLeft
        out[9] = tileTop
        out[10] = tileRight
        out[11] = tileBottom
        appendU32LE(ifbPointer, into: &out, at: 12)
        appendU32LE(frameTag, into: &out, at: 16)
        return out
    }
}

/// LSB-first bitstream writer with 16-bit alignment.
public struct DL3LSBBitWriter {
    private var bytes: [UInt8] = []
    private var accum: UInt64 = 0
    private var bitCount: Int = 0
    private var streamStart: Int = 0

    public init() {
        bytes.reserveCapacity(256)
    }

    init(prefixSize: Int) {
        bytes.reserveCapacity(max(prefixSize + 256, 256))
        if prefixSize > 0 {
            bytes.append(contentsOf: repeatElement(0, count: prefixSize))
        }
        streamStart = prefixSize
    }

    @inline(__always)
    public mutating func writeBits(_ code: UInt32, length: Int) {
        guard length > 0 else { return }
        accum |= UInt64(code) << bitCount
        bitCount += length
        while bitCount >= 32 {
            var word = UInt32(truncatingIfNeeded: accum).littleEndian
            withUnsafeBytes(of: &word) { bytes.append(contentsOf: $0) }
            accum >>= 32
            bitCount -= 32
        }
    }

    /// Flush remaining bits and pad the current stream to an even number of bytes.
    public mutating func finishAligned16() -> Data {
        _ = align16()
        return Data(bytes)
    }

    mutating func finishAligned16(maxBytes: Int) -> Data? {
        guard align16() <= maxBytes else { return nil }
        return Data(bytes)
    }

    mutating func finishBytes(maxBytes: Int) -> [UInt8]? {
        guard align16() <= maxBytes else { return nil }
        return bytes
    }

    /// Flush remaining bits, pad to 16-bit alignment, and append directly into `target`
    /// if the total written byte count is within `maxBytes`.
    mutating func writeAligned16(into target: inout Data, maxBytes: Int) -> Bool {
        guard align16() <= maxBytes else { return false }
        bytes.withUnsafeBufferPointer { buffer in
            if let base = buffer.baseAddress, !buffer.isEmpty {
                target.append(base, count: buffer.count)
            }
        }
        return true
    }

    mutating func align16() -> Int {
        while bitCount > 0 {
            bytes.append(UInt8(truncatingIfNeeded: accum))
            accum >>= 8
            bitCount -= 8
        }
        if (bytes.count - streamStart) & 1 != 0 {
            bytes.append(0)
        }
        accum = 0
        bitCount = 0
        streamStart = bytes.count
        return streamStart
    }
}

/// Canonical Huffman encoder and hardware decoder table builder.
public struct DL3CanonicalHuffmanTable: Equatable {
    public struct Code: Equatable {
        public let bits: UInt32
        public let length: Int
    }

    public struct HardwareDecodePair: Equatable {
        public let limit: UInt32
        public let baseOffset: UInt32
    }

    public let lengthCounts: [UInt16]
    public let codesBySymbol: [Int: Code]

    /// Compute the 24-entry hardware `(limit, baseOffset)` canonical Huffman decode table.
    public static func packHardwareDecodeTable(lengthCounts: [UInt16], slots: Int = 24) -> [HardwareDecodePair] {
        var pairs = Array(repeating: HardwareDecodePair(limit: 0, baseOffset: 0), count: slots)
        var code: UInt32 = 0
        var cumSymbols: UInt32 = 0
        let countLimit = min(slots, lengthCounts.count)
        for idx in 0..<countLimit {
            let shifted = code << 1
            let count = UInt32(lengthCounts[idx])
            code = shifted &+ count
            if count != 0 {
                pairs[idx] = HardwareDecodePair(limit: code, baseOffset: shifted &- cumSymbols)
            }
            cumSymbols &+= count
        }
        return pairs
    }

    /// Build a trivial fixed-width canonical table for `symbolCount` symbols (power-of-two friendly).
    public static func fixedWidth(symbols: [Int], bitWidth: Int) -> DL3CanonicalHuffmanTable {
        precondition(bitWidth >= 1 && bitWidth <= 16)
        var counts = Array(repeating: UInt16(0), count: bitWidth)
        counts[bitWidth - 1] = UInt16(symbols.count)
        var mapping: [Int: Code] = [:]
        for (idx, sym) in symbols.enumerated() {
            mapping[sym] = Code(bits: UInt32(idx), length: bitWidth)
        }
        return DL3CanonicalHuffmanTable(lengthCounts: counts, codesBySymbol: mapping)
    }
}

/// DL-6950 Codec 4 (`0x40`) Tile Group builder.
public struct DL3Codec4TileGroupEncoder {
    public struct BlockDC: Equatable {
        public let yDC: Int16
        public let cbDC: Int16
        public let crDC: Int16

        public init(yDC: Int16, cbDC: Int16, crDC: Int16) {
            self.yDC = yDC
            self.cbDC = cbDC
            self.crDC = crDC
        }
    }

    public let qTableCode: DL3CanonicalHuffmanTable.Code
    public let eobZeroCode: DL3CanonicalHuffmanTable.Code
    public let dcTable: DL3CanonicalHuffmanTable

    public init(
        qTableCode: DL3CanonicalHuffmanTable.Code,
        eobZeroCode: DL3CanonicalHuffmanTable.Code,
        dcTable: DL3CanonicalHuffmanTable
    ) {
        self.qTableCode = qTableCode
        self.eobZeroCode = eobZeroCode
        self.dcTable = dcTable
    }

    /// Encode a `widthBlocks x heightBlocks` DC-only (all AC coefficients zero) `0x40` Tile Group.
    /// Wire layout:
    /// - `[0]`           `0x40` (Codec 4 tile group opcode)
    /// - `[1]`           flags byte (`(qCode & 0x0f) | 0x10`)
    /// - `[2 ..< 2+pad]` `heightBlocks` uint16 row offsets (padded to 4-byte multiple if odd)
    /// - Shared bitstream: EOB=0 for every `(Cr, Cb, Y)` plane, followed by DPCM DC diffs `(Cr, Cb, Y)`
    /// - Per-row AC bitstreams (empty when AC == 0, each row offset recorded relative to TG start)
    public func encodeDCOnlyTileGroup(
        widthBlocks: Int,
        heightBlocks: Int,
        blocks: [BlockDC],
        modeFlags: UInt8 = 0
    ) -> Data {
        precondition(widthBlocks >= 0 && heightBlocks >= 0, "Tile group dimensions must be non-negative")
        precondition(blocks.count == widthBlocks * heightBlocks)
        var out = Data()
        out.append(0x40) // Codec 4 tile group header
        let flagsByte = UInt8((qTableCode.bits & 0x0f)) | 0x10 | (modeFlags & 0xe0)
        out.append(flagsByte)

        let rowTableOffset = out.count
        let rowTableBytes = heightBlocks * 2 + ((heightBlocks & 1) != 0 ? 2 : 0)
        out.append(Data(count: rowTableBytes))

        var writer = DL3LSBBitWriter()
        // 1. EOB / lastNonZero = 0 for every block's (Cr, Cb, Y) planes
        for _ in 0..<(blocks.count * 3) {
            writer.writeBits(eobZeroCode.bits, length: eobZeroCode.length)
        }
        // 2. DPCM DC coefficients in (Cr, Cb, Y) order
        var prevY: Int16 = 0
        var prevCb: Int16 = 0
        var prevCr: Int16 = 0
        for block in blocks {
            let diffCr = Int(block.crDC &- prevCr)
            let diffCb = Int(block.cbDC &- prevCb)
            let diffY = Int(block.yDC &- prevY)
            if let code = dcTable.codesBySymbol[diffCr] {
                writer.writeBits(code.bits, length: code.length)
            }
            if let code = dcTable.codesBySymbol[diffCb] {
                writer.writeBits(code.bits, length: code.length)
            }
            if let code = dcTable.codesBySymbol[diffY] {
                writer.writeBits(code.bits, length: code.length)
            }
            prevCr = block.crDC
            prevCb = block.cbDC
            prevY = block.yDC
        }
        out.append(writer.finishAligned16())

        // 3. Patch row offsets
        let rowStartOffset = UInt16(out.count)
        for row in 0..<heightBlocks {
            let pos = rowTableOffset + row * 2
            out[pos] = UInt8(rowStartOffset & 0xff)
            out[pos + 1] = UInt8((rowStartOffset >> 8) & 0xff)
        }
        return out
    }
}

/// Builds a complete sequence of DL3 `DataBlock` payloads for a DC-only Codec 4 (`0x40`)
/// color-bar test frame (Huffman tables + IFB StoreBlocks + BlitTileGroup + FrameSync).
public struct DL3TestPatternBuilder {
    public struct BuiltFrame {
        public let blocks: [DL3DataBlock]
        public let tileGroupCount: Int
        public let totalPayloadBytes: Int
    }

    public static func buildColorBars(
        widthPixels: Int,
        heightPixels: Int,
        frameId: UInt16 = 1,
        tileGroupWidthBlocks: Int = 8,
        tileGroupHeightBlocks: Int = 4
    ) -> BuiltFrame {
        let totalCols = max(1, (widthPixels + 7) / 8)
        let totalRows = max(1, (heightPixels + 7) / 8)
        let palette: [DL3Codec4TileGroupEncoder.BlockDC] = [
            .init(yDC: 20, cbDC: 0, crDC: 0),    // light gray
            .init(yDC: 10, cbDC: -10, crDC: 10), // warm red/orange
            .init(yDC: 10, cbDC: 10, crDC: -10), // cool blue/cyan
            .init(yDC: 0, cbDC: 0, crDC: 0)      // mid gray
        ]
        let dcSymbols = [-30, -20, -10, 0, 10, 20, 30, 40]
        let dcTable = DL3CanonicalHuffmanTable.fixedWidth(symbols: dcSymbols, bitWidth: 3)
        let eobTable = DL3CanonicalHuffmanTable.fixedWidth(symbols: [0, 1], bitWidth: 1)
        let encoder = DL3Codec4TileGroupEncoder(
            qTableCode: .init(bits: 0, length: 1),
            eobZeroCode: eobTable.codesBySymbol[0]!,
            dcTable: dcTable
        )

        var blocks: [DL3DataBlock] = [
            DL3DataBlock.huffmanPackedTable(tableId: 0, lengthCounts: eobTable.lengthCounts),
            DL3DataBlock.huffmanPackedTable(tableId: 1, lengthCounts: dcTable.lengthCounts)
        ]

        var ifbCursor: UInt32 = 0
        var tgCount = 0
        var rowStart = 0
        while rowStart < totalRows {
            let tgH = min(tileGroupHeightBlocks, totalRows - rowStart)
            var colStart = 0
            while colStart < totalCols {
                let tgW = min(tileGroupWidthBlocks, totalCols - colStart)
                var tgBlocks: [DL3Codec4TileGroupEncoder.BlockDC] = []
                tgBlocks.reserveCapacity(tgW * tgH)
                for localRow in 0..<tgH {
                    for localCol in 0..<tgW {
                        let globalCol = colStart + localCol
                        let barIdx = (globalCol * palette.count) / max(1, totalCols)
                        let base = palette[min(barIdx, palette.count - 1)]
                        let shade: Int16 = ((rowStart + localRow) & 1) == 0 ? 0 : 0
                        tgBlocks.append(.init(yDC: base.yDC &+ shade, cbDC: base.cbDC, crDC: base.crDC))
                    }
                }
                let tgData = encoder.encodeDCOnlyTileGroup(
                    widthBlocks: tgW,
                    heightBlocks: tgH,
                    blocks: tgBlocks
                )
                let store = DL3DataBlock.storeBlock(ifbAddress: ifbCursor, payload: tgData)
                let tileParam = UInt32(colStart & 0xffff) | (UInt32(rowStart & 0xffff) << 16)
                let blit = DL3DataBlock.blitTileGroup(flags: 0x01, ifbAddress: ifbCursor, tileParam: tileParam)
                blocks.append(store)
                blocks.append(blit)

                let alignedAdvance = UInt32((tgData.count + 2 + 3) & ~3)
                ifbCursor &+= alignedAdvance
                tgCount += 1
                colStart += tgW
            }
            rowStart += tgH
        }

        blocks.append(DL3DataBlock.frameSync(frameId: frameId))
        let totalBytes = blocks.reduce(0) { $0 + $1.encode().count }
        return BuiltFrame(blocks: blocks, tileGroupCount: tgCount, totalPayloadBytes: totalBytes)
    }

    /// Build a raw uncompressed (`0x03` NM32) bright green box with a white border centered on the display.
    /// Emits the full uncompressed stream sequence:
    /// `0x08` decoderInit -> `0x0b` streamConfig -> `0x04` setFBAddresses -> `0x03` rawRects (64x8 NM32)
    /// -> `0x05` presentFrame -> `0x04` setFBAddresses -> `0x0c` frameSync.
    public static func buildRawBox(
        screenWidth: Int,
        screenHeight: Int,
        boxWidth: Int = 1000,
        boxHeight: Int = 600,
        borderWidth: Int = 40,
        clearBackground: Bool = false,
        solidGreen: Bool = false,
        fbAddress: UInt32 = 0x0000_0000,
        fbBank: UInt8 = 0,
        refFbAddress: UInt32 = 0x0200_0000,
        refFbBank: UInt8 = 1,
        strideAlignBytes: Int = 0x1000, // 4096B alignment (e.g. ceil(3440*4/4096)*4096 = 16384 / 0x4000)
        frameId: UInt16 = 1
    ) -> BuiltFrame {
        let clampedW = min(boxWidth, screenWidth)
        let clampedH = min(boxHeight, screenHeight)
        let originX = max(0, (screenWidth - clampedW) / 2)
        let originY = max(0, (screenHeight - clampedH) / 2)
        let boxEndX = originX + clampedW
        let boxEndY = originY + clampedH

        let minStrideBytes = ((screenWidth + 7) / 8) * 8 * 4 // NM32 = 4 bytes/pixel
        let strideBytes: Int
        if strideAlignBytes > 0 {
            strideBytes = ((minStrideBytes + strideAlignBytes - 1) / strideAlignBytes) * strideAlignBytes
        } else {
            strideBytes = (((screenWidth + 127) / 128) * 128) * 4
        }
        var blocks: [DL3DataBlock] = [
            DL3DataBlock.decoderInit(version: 0x0208),
            DL3DataBlock.streamConfig(
                width: UInt16(clamping: screenWidth),
                height: UInt16(clamping: screenHeight),
                strideBytes: UInt16(clamping: strideBytes),
                pixelFormat: 1,
                codec4: true
            ),
            // Bind target (back) and reference (front) framebuffer addresses before blitting
            DL3DataBlock.blitTileGroup(flags: fbBank, ifbAddress: fbAddress, tileParam: refFbAddress)
        ]

        let paintStartX = clearBackground ? 0 : originX
        let paintStartY = clearBackground ? 0 : originY
        let paintEndX = clearBackground ? screenWidth : boxEndX
        let paintEndY = clearBackground ? screenHeight : boxEndY

        let stripW = 64
        let stripH = 8 // 64x8 strips for NM32 (bpp=4 -> 2048 B)
        let blackChunk = Data(count: stripW * stripH * 4)
        var greenChunk = Data(count: stripW * stripH * 4)
        if solidGreen {
            greenChunk.withUnsafeMutableBytes { rawBuf in
                let dst = rawBuf.bindMemory(to: UInt8.self)
                for p in 0..<(stripW * stripH) {
                    dst[p * 4] = 0x00
                    dst[p * 4 + 1] = 0xff
                    dst[p * 4 + 2] = 0x00
                    dst[p * 4 + 3] = 0xff
                }
            }
        }
        var rectCount = 0
        var curY = paintStartY
        while curY < paintEndY {
            let curH = min(stripH, paintEndY - curY)
            var curX = paintStartX
            while curX < paintEndX {
                let curW = min(stripW, paintEndX - curX)
                let pixels: Data
                if solidGreen {
                    if curW == stripW && curH == stripH {
                        pixels = greenChunk
                    } else {
                        var buf = Data(count: curW * curH * 4)
                        buf.withUnsafeMutableBytes { rawBuf in
                            let dst = rawBuf.bindMemory(to: UInt8.self)
                            for p in 0..<(curW * curH) {
                                dst[p * 4] = 0x00
                                dst[p * 4 + 1] = 0xff
                                dst[p * 4 + 2] = 0x00
                                dst[p * 4 + 3] = 0xff
                            }
                        }
                        pixels = buf
                    }
                } else {
                    let overlapsBox = (curX + curW > originX) && (curX < boxEndX)
                        && (curY + curH > originY) && (curY < boxEndY)
                    if !overlapsBox && curW == stripW && curH == stripH {
                        pixels = blackChunk
                    } else {
                        var buf = Data(count: curW * curH * 4)
                        if overlapsBox {
                            buf.withUnsafeMutableBytes { rawBuf in
                                let dst = rawBuf.bindMemory(to: UInt8.self)
                                for row in 0..<curH {
                                    let py = curY + row
                                    if py < originY || py >= boxEndY { continue }
                                    let boxRow = py - originY
                                    for col in 0..<curW {
                                        let px = curX + col
                                        if px < originX || px >= boxEndX { continue }
                                        let boxCol = px - originX
                                        let isBorder = boxRow < borderWidth
                                            || boxRow >= (clampedH - borderWidth)
                                            || boxCol < borderWidth
                                            || boxCol >= (clampedW - borderWidth)
                                        let idx = (row * curW + col) * 4
                                        if isBorder {
                                            dst[idx] = 0xff
                                            dst[idx + 1] = 0xff
                                            dst[idx + 2] = 0xff
                                            dst[idx + 3] = 0xff
                                        } else {
                                            dst[idx] = 0x00
                                            dst[idx + 1] = 0xff
                                            dst[idx + 2] = 0x00
                                            dst[idx + 3] = 0xff
                                        }
                                    }
                                }
                            }
                        }
                        pixels = buf
                    }
                }
                blocks.append(DL3DataBlock.rawRect(
                    posX: UInt16(curX),
                    posY: UInt16(curY),
                    width: UInt16(curW),
                    height: UInt16(curH),
                    pixelFormat: 0x01,
                    pixels: pixels
                ))
                rectCount += 1
                curX += curW
            }
            curY += curH
        }
        blocks.append(DL3DataBlock.presentFrame(
            ifbAddress: fbAddress,
            flags: fbBank,
            param: 0,
            frameSeq: UInt8(frameId & 0xff)
        ))
        // After swap+present, re-bind next back buffer and newly presented front buffer
        blocks.append(DL3DataBlock.blitTileGroup(flags: refFbBank, ifbAddress: refFbAddress, tileParam: fbAddress))
        blocks.append(DL3DataBlock.frameSync(frameId: frameId))
        let totalBytes = blocks.reduce(0) { $0 + $1.encode().count }
        return BuiltFrame(blocks: blocks, tileGroupCount: rectCount, totalPayloadBytes: totalBytes)
    }
}

func putU16LE(_ val: UInt16, into data: inout Data, at offset: Int) {
    data[offset] = UInt8(val & 0xff)
    data[offset + 1] = UInt8((val >> 8) & 0xff)
}

private func appendU32LE(_ val: UInt32, into data: inout Data, at offset: Int) {
    data[offset] = UInt8(val & 0xff)
    data[offset + 1] = UInt8((val >> 8) & 0xff)
    data[offset + 2] = UInt8((val >> 16) & 0xff)
    data[offset + 3] = UInt8((val >> 24) & 0xff)
}
