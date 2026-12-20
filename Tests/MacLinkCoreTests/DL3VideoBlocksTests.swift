import XCTest
@testable import MacLinkCore

final class DL3VideoBlocksTests: XCTestCase {
    func testRawRectCanUseFullDataBlockSize() {
        let pixels = Data(repeating: 0xa5, count: 982 * 4)
        let wire = DL3DataBlock.rawRect(posX: 0, posY: 0, width: 982, height: 1, pixels: pixels).encode()

        XCTAssertEqual(wire.count, DL3DataBlock.maxTotalBytes)
        XCTAssertEqual(Array(wire.prefix(3)), [0x62, 0x0f, 0x03])
        XCTAssertEqual(Data(wire.suffix(pixels.count)), pixels)
    }

    func testFrameSyncBlockWireLayout() {
        let raw = DL3DataBlock.frameSync(frameId: 0x1234).encode()
        // len = 4 (total 6 - 2), opcode 0x0c, 0x00, frameId LE
        XCTAssertEqual([UInt8](raw), [0x04, 0x00, 0x0c, 0x00, 0x34, 0x12])
    }

    func testStoreBlock4ByteAlignmentWireLayout() {
        // 5-byte payload -> rawWithLen=7 -> alignedWithLen=8 -> paddedPayload=6
        let payload = Data([0x40, 0x10, 0xaa, 0xbb, 0xcc])
        let raw = DL3DataBlock.storeBlock(ifbAddress: 0x0001_0007, payload: payload).encode()
        // [0..1] len = total-2, [2]=0x80, [3]=0x00, [4..7]=ifbAddr&~3, [8..9]=6, [10..15]=payload+pad
        XCTAssertEqual(raw.count, 16)
        XCTAssertEqual(raw[0], 14)
        XCTAssertEqual(raw[1], 0)
        XCTAssertEqual(raw[2], 0x80)
        XCTAssertEqual(raw[3], 0x00)
        XCTAssertEqual(raw[4], 0x04) // 0x00010007 & ~3 = 0x00010004
        XCTAssertEqual(raw[5], 0x00)
        XCTAssertEqual(raw[6], 0x01)
        XCTAssertEqual(raw[7], 0x00)
        XCTAssertEqual(raw[8], 6)
        XCTAssertEqual(raw[9], 0)
        XCTAssertEqual([UInt8](raw[10..<16]), [0x40, 0x10, 0xaa, 0xbb, 0xcc, 0x00])
    }

    func testBlitTileGroupBlockWireLayout() {
        let raw = DL3DataBlock.blitTileGroup(flags: 0x03, ifbAddress: 0x0002_0000, tileParam: 0x0005_0007).encode()
        XCTAssertEqual(raw.count, 12)
        XCTAssertEqual(raw[0], 10)
        XCTAssertEqual(raw[2], 0x04)
        XCTAssertEqual(raw[3], 0x03)
        XCTAssertEqual(raw[4], 0x00)
        XCTAssertEqual(raw[6], 0x02)
        XCTAssertEqual(raw[8], 0x07)
        XCTAssertEqual(raw[10], 0x05)
    }

    func testFrameSectionPacketQuantizesTo16x16Tiles() {
        let fsp = DL3FrameSectionPacket(
            pixelX: 32,
            pixelY: 48,
            pixelWidth: 3440,
            pixelHeight: 1440,
            sectionIndex: 2,
            isFirst: true,
            hasNext: true,
            ifbPointer: 0x0000_1000,
            frameTag: 0x42
        ).encode()
        XCTAssertEqual(fsp.count, 20)
        XCTAssertEqual(fsp[4], 0x14) // hasNext (0x10) | isFirst (0x04)
        XCTAssertEqual(fsp[5], 2)
        XCTAssertEqual(fsp[8], 2)    // 32 >> 4
        XCTAssertEqual(fsp[9], 3)    // 48 >> 4
        XCTAssertEqual(fsp[10], 217) // (32 + 3440 + 15) >> 4
        XCTAssertEqual(fsp[11], 93)  // (48 + 1440 + 15) >> 4
    }

    func testCanonicalHuffmanHardwareTablePacking() {
        // Length 1: 1 symbol (code 0), Length 2: 2 symbols (codes 10, 11)
        // Canonical decode table limit/base-offset computation:
        //   len=1: shifted=0, count=1 -> code=1, limit=1, baseOffset=0-0=0, cum=1
        //   len=2: shifted=2, count=2 -> code=4, limit=4, baseOffset=2-1=1, cum=3
        let pairs = DL3CanonicalHuffmanTable.packHardwareDecodeTable(lengthCounts: [1, 2], slots: 4)
        XCTAssertEqual(pairs[0], .init(limit: 1, baseOffset: 0))
        XCTAssertEqual(pairs[1], .init(limit: 4, baseOffset: 1))
        XCTAssertEqual(pairs[2], .init(limit: 0, baseOffset: 0))
    }

    func testPackedHuffmanTableWritesLimitsThenBaseOffsets() {
        let wire = DL3DataBlock.huffmanPackedTable(tableId: 4, lengthCounts: [1, 0, 2, 4]).encode()
        var expected = Data([
            0xc2, 0, 0x0d, 4,
            1, 0, 0, 0, 0, 0, 0, 0, 6, 0, 0, 0, 16, 0, 0, 0,
        ])
        expected.append(Data(count: 20 * 4))
        expected.append(contentsOf: [
            0, 0, 0, 0, 0, 0, 0, 0, 3, 0, 0, 0, 9, 0, 0, 0,
        ])
        expected.append(Data(count: 20 * 4))
        XCTAssertEqual(wire, expected)
    }

    func testDecoderInitVersionCanSelectType2OrCodec4() {
        XCTAssertEqual(DL3DataBlock.decoderInit().encode(), Data([4, 0, 8, 4, 3, 0]))
        XCTAssertEqual(DL3DataBlock.decoderInit(version: 0x0208).encode(), Data([4, 0, 8, 8, 2, 0]))
    }

    func testCodec4DCOnlyTileGroupStructure() {
        let dcTable = DL3CanonicalHuffmanTable.fixedWidth(symbols: [0, 10, -10, 20], bitWidth: 2)
        let encoder = DL3Codec4TileGroupEncoder(
            qTableCode: .init(bits: 0, length: 1),
            eobZeroCode: .init(bits: 0, length: 1),
            dcTable: dcTable
        )
        // 2x1 tile group (2 blocks, heightBlocks=1 -> row table padded from 2B to 4B!)
        let blocks = [
            DL3Codec4TileGroupEncoder.BlockDC(yDC: 10, cbDC: 0, crDC: 0),
            DL3Codec4TileGroupEncoder.BlockDC(yDC: 10, cbDC: 0, crDC: 0)
        ]
        let tgBytes = encoder.encodeDCOnlyTileGroup(widthBlocks: 2, heightBlocks: 1, blocks: blocks)
        XCTAssertEqual(tgBytes[0], 0x40) // Codec 4 TG header
        XCTAssertEqual(tgBytes[1], 0x10) // qTable=0 | 0x10
        // Header (2B) + padded row table (4B) + shared bitstream (6 EOB + 12 DC = 18 bits -> 4B aligned16)
        XCTAssertEqual(tgBytes.count, 10)
        // Row 0 offset at bytes [2..3] points to end of shared bitstream (offset 10)
        let row0Offset = UInt16(tgBytes[2]) | (UInt16(tgBytes[3]) << 8)
        XCTAssertEqual(row0Offset, 10)
        // Must fit cleanly inside a DL-6950 StoreBlock
        let store = DL3DataBlock.storeBlock(ifbAddress: 0x0000_0000, payload: tgBytes).encode()
        XCTAssertLessThanOrEqual(store.count, DL3DataBlock.maxTotalBytes)
    }

    func testOutputPowerAndBindRPCBuildersEncodeExpectedOpcodes() {
        let pwr = DL3RPCMessage.setOutputPower(outputId: 0, enabled: true, seq: 1).encode()
        XCTAssertEqual(pwr[2], 0x40)
        XCTAssertEqual([UInt8](pwr[22..<24]), [0x00, 0x00])

        let bind = DL3RPCMessage.bindOutputToHead(outputId: 0, headId: 0, seq: 2).encode()
        XCTAssertEqual(bind[2], 0x23)
        XCTAssertEqual([UInt8](bind[22..<24]), [0x00, 0x00])
    }

    func testColorBarTestPatternBuildsValidVideoBlockStream() {
        let built = DL3TestPatternBuilder.buildColorBars(widthPixels: 64, heightPixels: 32, frameId: 5)
        // 64x32 -> 8x4 blocks -> 1 tile group (8x4) -> 2 Huffman + 1 Store + 1 Blit + 1 FrameSync = 5 blocks
        XCTAssertEqual(built.tileGroupCount, 1)
        XCTAssertEqual(built.blocks.count, 5)
        XCTAssertEqual(built.blocks[0].opcode, .huffmanPackedTable)
        XCTAssertEqual(built.blocks[1].opcode, .huffmanPackedTable)
        XCTAssertEqual(built.blocks[2].opcode, .storeBlock)
        XCTAssertEqual(built.blocks[3].opcode, .blitTileGroup)
        XCTAssertEqual(built.blocks[4].opcode, .frameSync)
        for block in built.blocks {
            XCTAssertLessThanOrEqual(block.encode().count, DL3DataBlock.maxTotalBytes)
        }
        XCTAssertEqual(DL3USBTransport.videoEndpointAddress(forChannel: 0), 0x08)
        XCTAssertEqual(DL3USBTransport.videoEndpointAddress(forChannel: 0x10), 0x08)
        XCTAssertEqual(DL3USBTransport.videoEndpointAddress(forChannel: 1), 0x0b)
        XCTAssertEqual(DL3USBTransport.videoEndpointAddress(forChannel: 0x11), 0x0b)
        XCTAssertEqual(DL3USBTransport.videoEndpointAddress(forChannel: 10), 0x0a)
        XCTAssertEqual(DL3USBTransport.videoEndpointAddress(forChannel: 11), 0x0c)
    }

    func testRawRect0x03AndRawBoxFrameBuilder() {
        let pixels = Data([0x20, 0xff, 0x20, 0xff, 0xff, 0xff, 0xff, 0xff])
        let rect = DL3DataBlock.rawRect(posX: 100, posY: 200, width: 2, height: 1, pixels: pixels).encode()
        XCTAssertEqual(rect.count, 12 + 8)
        XCTAssertEqual(rect[2], 0x03)
        XCTAssertEqual(rect[3], 0x01)
        XCTAssertEqual(UInt16(rect[4]) | (UInt16(rect[5]) << 8), 100)
        XCTAssertEqual(UInt16(rect[6]) | (UInt16(rect[7]) << 8), 200)
        XCTAssertEqual(UInt16(rect[8]) | (UInt16(rect[9]) << 8), 2)
        XCTAssertEqual(UInt16(rect[10]) | (UInt16(rect[11]) << 8), 1)

        let box = DL3TestPatternBuilder.buildRawBox(screenWidth: 3440, screenHeight: 1440, boxWidth: 128, boxHeight: 16)
        // 2x2 strips (64x8) = 4 raw rects + decoderInit + streamConfig + setFB(0x04)
        // + presentFrame(0x05) + setFB(0x04) + frameSync(0x0c) = 10 blocks
        XCTAssertEqual(box.tileGroupCount, 4)
        XCTAssertEqual(box.blocks.count, 10)
        XCTAssertEqual(box.blocks[0].opcode, .decoderInit)
        XCTAssertEqual(box.blocks[1].opcode, .streamConfig)
        // Verify Codec 4 EOB/DC table IDs [0x09, 0x0a, 0x08, 0x08],
        // NM32 pixelFormat=1 at body[5]/[13], and DL-6950 4096B-aligned strideBytes=16384 (0x4000) at body[11..12]
        let cfg = box.blocks[1].body
        XCTAssertEqual([UInt8](cfg[0..<4]), [0x09, 0x0a, 0x08, 0x08])
        XCTAssertEqual(cfg[5], 1)
        XCTAssertEqual(cfg[13], 1)
        XCTAssertEqual(UInt16(cfg[11]) | (UInt16(cfg[12]) << 8), 0x4000)
        // Verify config vs frame-data subchannel routing
        XCTAssertTrue(DL3VideoBlockOpcode.decoderInit.usesConfigSubchannel)
        XCTAssertTrue(DL3VideoBlockOpcode.streamConfig.usesConfigSubchannel)
        XCTAssertTrue(DL3VideoBlockOpcode.tileConfig.usesConfigSubchannel)
        XCTAssertTrue(DL3VideoBlockOpcode.quantTable.usesConfigSubchannel)
        XCTAssertTrue(DL3VideoBlockOpcode.huffmanPackedTable.usesConfigSubchannel)
        XCTAssertFalse(DL3VideoBlockOpcode.rawRect.usesConfigSubchannel)
        XCTAssertFalse(DL3VideoBlockOpcode.blitTileGroup.usesConfigSubchannel)
        XCTAssertFalse(DL3VideoBlockOpcode.presentFrame.usesConfigSubchannel)
        XCTAssertFalse(DL3VideoBlockOpcode.frameSync.usesConfigSubchannel)
        // Verify block 0x07 (tileConfig) & block 0x0a (quantTable) exact wire lengths
        XCTAssertEqual([UInt8](DL3DataBlock.tileConfig(enabled: true, scaleX: 1, scaleY: 1).encode()),
                       [0x06, 0x00, 0x07, 0x01, 0x01, 0x01, 0x07, 0x00])
        let qBlock = DL3DataBlock.quantTable(tableId: 0).encode()
        XCTAssertEqual(qBlock.count, 84) // 2B len + 1B opcode + 81B body
        XCTAssertEqual(qBlock[2], 0x0a)
        XCTAssertEqual(box.blocks[2].opcode, .blitTileGroup) // 0x04 setFBAddresses(back=0x0, front=0x02000000)
        XCTAssertEqual([UInt8](box.blocks[2].body), [
            0x00,                   // fbBank = 0
            0x00, 0x00, 0x00, 0x00, // writeFB = 0x00000000
            0x00, 0x00, 0x00, 0x02  // refFB   = 0x02000000
        ])
        XCTAssertEqual(box.blocks[3].opcode, .rawRect)
        let postSetFB = box.blocks[box.blocks.count - 2]
        XCTAssertEqual(postSetFB.opcode, .blitTileGroup) // 0x04 swapped after presentFrame
        XCTAssertEqual([UInt8](postSetFB.body), [
            0x01,                   // refFbBank = 1
            0x00, 0x00, 0x00, 0x02, // nextBackFB = 0x02000000
            0x00, 0x00, 0x00, 0x00  // presentedFB = 0x00000000
        ])
        let present = box.blocks[box.blocks.count - 3]
        XCTAssertEqual(present.opcode, .presentFrame)
        XCTAssertEqual([UInt8](present.encode()), [
            0x08, 0x00,             // content len = 8 (1 + 7)
            0x05,                   // opcode = presentFrame
            0x00,                   // fbBank = 0
            0x00, 0x00, 0x00, 0x00, // fbAddress = 0x00000000
            0x00,                   // flags = 0
            0x01,                   // frameSeq = 1
        ])
        XCTAssertEqual(box.blocks[box.blocks.count - 2].opcode, .blitTileGroup)
        XCTAssertEqual(box.blocks.last?.opcode, .frameSync)
        for block in box.blocks {
            XCTAssertLessThanOrEqual(block.encode().count, DL3DataBlock.maxTotalBytes)
        }
    }

    func testColorBars1366x768HasNonOverlappingIFBAddresses() {
        let built = DL3TestPatternBuilder.buildColorBars(widthPixels: 1366, heightPixels: 768, frameId: 1)
        XCTAssertGreaterThan(built.tileGroupCount, 1)

        var previousEnd: UInt32 = 0
        var sawMultipleOfFourTG = false
        var storeCount = 0

        for idx in built.blocks.indices where built.blocks[idx].opcode == .storeBlock {
            let store = built.blocks[idx]
            let body = store.body
            XCTAssertGreaterThanOrEqual(body.count, 7)

            let addr = UInt32(body[1])
                | (UInt32(body[2]) << 8)
                | (UInt32(body[3]) << 16)
                | (UInt32(body[4]) << 24)
            let storedLen = UInt16(body[5]) | (UInt16(body[6]) << 8)
            // `storeBlock` writes 2-byte length header + `storedLen` padded payload bytes in IFB VRAM.
            let vramSpan = UInt32(storedLen) + 2
            XCTAssertEqual(addr & 3, 0, "IFB address must be 4-byte aligned")
            XCTAssertEqual(vramSpan & 3, 0, "IFB span must be 4-byte aligned")
            XCTAssertEqual(Int(vramSpan), body.count - 5)

            if storeCount > 0 {
                XCTAssertGreaterThanOrEqual(
                    addr,
                    previousEnd,
                    "Tile group #\(storeCount) at 0x\(String(addr, radix: 16)) overlaps previous end 0x\(String(previousEnd, radix: 16))"
                )
            }
            // For DC-only tile groups, row 0 offset (tgData[2..3] = body[9..10]) equals tgData.count.
            let tgLen = Int(body[9]) | (Int(body[10]) << 8)
            if (tgLen % 4) == 0 {
                sawMultipleOfFourTG = true
            }

            // Matching blit immediately follows each storeBlock
            XCTAssertLessThan(idx + 1, built.blocks.count)
            let blit = built.blocks[idx + 1]
            XCTAssertEqual(blit.opcode, .blitTileGroup)
            let blitAddr = UInt32(blit.body[1])
                | (UInt32(blit.body[2]) << 8)
                | (UInt32(blit.body[3]) << 16)
                | (UInt32(blit.body[4]) << 24)
            XCTAssertEqual(blitAddr, addr)

            previousEnd = addr + vramSpan
            storeCount += 1
        }

        XCTAssertEqual(storeCount, built.tileGroupCount)
        XCTAssertTrue(sawMultipleOfFourTG, "1366x768 should exercise tile groups whose tgData.count % 4 == 0")
    }
}
