import XCTest
@testable import MacLinkCore

final class DL3ProtocolTests: XCTestCase {
    func testResetHandshakeWireBytes() throws {
        // 16-byte DL3 reset handshake frame: length=12 (0x000c), type=RESET (0x01), flags=.end (0x10)
        let encoded = DL3Packet.resetHandshake().encode()
        XCTAssertEqual(encoded.count, 16)
        XCTAssertEqual(
            [UInt8](encoded),
            [0x00, 0x00, 0x0c, 0x00, 0x01, 0x10, 0x00, 0x00,
             0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]
        )

        let decoded = try DL3Packet.decode(encoded)
        XCTAssertEqual(decoded.type, .reset)
        XCTAssertEqual(decoded.flags, [.end])
        XCTAssertEqual(decoded.extHeaderOffset, 0)
        XCTAssertTrue(decoded.payload.isEmpty)
    }

    func testInitialMapPacketWireLayout() throws {
        // Initial MAP packet: len=0x8c (12+128), type=MAP(3), 128-byte zero payload
        let encoded = DL3Packet.initialMap().encode()
        XCTAssertEqual(encoded.count, 144)
        XCTAssertEqual(encoded[2], 0x8c)
        XCTAssertEqual(encoded[3], 0x00)
        XCTAssertEqual(encoded[4], 0x03)
        XCTAssertEqual(encoded[11], 0x00)

        let decoded = try DL3Packet.decode(encoded)
        XCTAssertEqual(decoded.type, .map)
        XCTAssertEqual(decoded.payload.count, 128)
        XCTAssertTrue(decoded.payload.allSatisfy { $0 == 0 })
    }

    func testTransPacketWithExtendedHeaderOffsetRoundTrip() throws {
        let rpcBytes = DL3RPCMessage.getEdid(outputId: 1, seq: 7).encode()
        let pkt = DL3Packet.transaction(payload: rpcBytes, flags: [.end, .header], extHeaderOffset: 4)
        let wire = pkt.encode()
        XCTAssertEqual(wire.count, 16 + 4 + rpcBytes.count)
        XCTAssertEqual(wire[4], DL3PacketType.trans.rawValue)
        XCTAssertEqual(wire[11], 4)

        let decoded = try DL3Packet.decode(wire)
        XCTAssertEqual(decoded.type, .trans)
        XCTAssertEqual(decoded.extHeaderOffset, 4)
        XCTAssertEqual(decoded.payload, rpcBytes)
    }

    func testOpenOutAndInSessionPacketsWireLayout() throws {
        let outPkt = DL3Packet.openOutSession(channelId: 4, sessionSeq: 0, epoch: 1).encode()
        XCTAssertEqual(outPkt.count, 32)
        XCTAssertEqual(outPkt[2], 0x1c)
        XCTAssertEqual(outPkt[4], 0x02) // TRANS
        XCTAssertEqual(outPkt[8], 0x20) // seq 0 | (epoch 1 << 5)
        XCTAssertEqual(outPkt[16], 0x04) // ch 4 (RPC OUT)

        let inPkt = DL3Packet.openInSession(channelId: 5, sessionSeq: 1, epoch: 1).encode()
        XCTAssertEqual(inPkt.count, 32)
        XCTAssertEqual(inPkt[2], 0x1c)
        XCTAssertEqual(inPkt[4], 0x02) // TRANS
        XCTAssertEqual(inPkt[8], 0x21) // seq 1 | (epoch 1 << 5)
        XCTAssertEqual(inPkt[16], 0x05) // ch 5 (RPC IN)
        XCTAssertEqual(inPkt[18], 0x08) // IN plaintext flag
    }

    func testRpcDataOut16BytePaddingWireLayout() throws {
        // 23-byte EDID request -> padded to 32 bytes (pad=9), length = 32 | 12 = 44 (0x2c)
        let rpcBytes = DL3RPCMessage.getEdid(outputId: 0, seq: 2).encode()
        XCTAssertEqual(rpcBytes.count, 23)
        let pkt = DL3Packet.rpcDataOut(payload: rpcBytes, sessionByte: 0x20)
        let wire = pkt.encode()
        XCTAssertEqual(wire.count, 16 + 32)
        XCTAssertEqual(wire[2], 0x2c) // 32 + 12
        XCTAssertEqual(wire[4], 0x04) // type = DATA (4)
        XCTAssertEqual(wire[8], 0x20) // sessionByte
        XCTAssertEqual(wire[10], 9)   // padBytes = 32 - 23
        let decoded = try DL3Packet.decode(wire)
        XCTAssertEqual(decoded.unpaddedPayload, rpcBytes)
    }

    func testDualSessionOpensUseTheSameWireChannelWithDifferentFlags() {
        let sessionA = DL3Packet.openOutSession(channelId: 0, sessionSeq: 2, epoch: 1, sessionFlags: 0x0000).encode()
        let sessionB = DL3Packet.openOutSession(channelId: 0, sessionSeq: 3, epoch: 1, sessionFlags: 0x0010).encode()
        XCTAssertEqual(sessionA[8], 0x22)
        XCTAssertEqual(sessionB[8], 0x23)
        XCTAssertEqual(Array(sessionA[16..<20]), [0x00, 0x00, 0x00, 0x00])
        XCTAssertEqual(Array(sessionB[16..<20]), [0x00, 0x00, 0x10, 0x00])
    }

    func testDualSessionTileGroupsAlternateEvery16PixelRows() {
        let opcodes: [UInt8] = [0x40, 0x01]
        let rows: [(y: UInt8, sendA: Bool)] = [(0, true), (15, true), (16, false), (31, false), (32, true)]
        for opcode in opcodes {
            for (y, sendA) in rows {
                // x=16 has bit 4 set regardless of y; only the low byte of y selects the session.
                let encoded = Data([0x06, 0x00, opcode, 0x00, 0x10, 0x00, y, 0x00])
                let targets = DL3USBTransport.dualSessionRouteTargets(forEncodedBlock: encoded)
                XCTAssertEqual(targets.sendA, sendA, "opcode \(opcode), y=\(y)")
                XCTAssertEqual(targets.sendB, !sendA, "opcode \(opcode), y=\(y)")
            }
        }
    }

    func testDualSessionRoutesPresentAndRawToAOnly() {
        let present = DL3DataBlock.presentFrame(ifbAddress: 0x0010_0000)
        let raw = DL3DataBlock.rawRect(posX: 0, posY: 16, width: 1, height: 1, pixels: Data(count: 4))
        for block in [present, raw] {
            let targets = DL3USBTransport.dualSessionRouteTargets(forEncodedBlock: block.encode())
            XCTAssertTrue(targets.sendA, "opcode \(block.opcode)")
            XCTAssertFalse(targets.sendB, "opcode \(block.opcode)")
        }
    }

    func testDualSessionBroadcastsConfigBlitAndSync() {
        let opcodes: [UInt8] = [0x07, 0x08, 0x09, 0x0a, 0x0b, 0x0d, 0x04, 0x0c]
        for opcode in opcodes {
            let targets = DL3USBTransport.dualSessionRouteTargets(forEncodedBlock: Data([0x01, 0x00, opcode]))
            XCTAssertTrue(targets.sendA, "opcode \(opcode)")
            XCTAssertTrue(targets.sendB, "opcode \(opcode)")
        }
    }

    func testDualSessionRouteHandlesSlicedAndTruncatedBlocks() {
        let wire = Data([0xff, 0x06, 0x00, 0x40, 0x00, 0x00, 0x00, 0x10, 0x00])
        let encoded = wire.dropFirst()
        let targets = DL3USBTransport.dualSessionRouteTargets(forEncodedBlock: encoded)
        XCTAssertFalse(targets.sendA)
        XCTAssertTrue(targets.sendB)

        for truncated in [encoded.prefix(2), encoded.prefix(6)] {
            let targets = DL3USBTransport.dualSessionRouteTargets(forEncodedBlock: truncated)
            XCTAssertFalse(targets.sendA)
            XCTAssertFalse(targets.sendB)
        }
    }

    func testRPCKeepaliveFrameUsesLittleEndianTimeoutAndEightPaddingBytes() {
        let request = DL3RPCMessage.keepalive(timeoutMs: 10_000, seq: 0x1234)
        let wire = DL3Packet.rpcDataOut(payload: request.encode(), sessionByte: 0x20).encode()
        XCTAssertEqual(
            [UInt8](wire),
            [
                0x00, 0x00, 0x2c, 0x00, 0x04, 0x00, 0x00, 0x00,
                0x20, 0x00, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00,
                0x16, 0x00, 0x75, 0x00, 0x34, 0x12,
                0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
                0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
                0x10, 0x27,
                0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
            ]
        )
    }

    func testRPC22ByteHeaderWireLayout() throws {
        // Opcode 0x21 (EDID), 1-byte payload [0x00] -> total 23 bytes, length field = 21 (0x0015)
        let msg = DL3RPCMessage.getEdid(outputId: 0, seq: 0x1234)
        let raw = msg.encode()
        XCTAssertEqual(raw.count, 23)
        XCTAssertEqual(raw[0], 21)
        XCTAssertEqual(raw[1], 0)
        XCTAssertEqual(raw[2], 0x21)
        XCTAssertEqual(raw[3], 0x00)
        XCTAssertEqual(raw[4], 0x34)
        XCTAssertEqual(raw[5], 0x12)
        XCTAssertTrue(raw[6..<22].allSatisfy { $0 == 0 })
        XCTAssertEqual(raw[22], 0x00)

        let parsed = try DL3RPCMessage.decode(raw)
        XCTAssertEqual(parsed, msg)
    }

    func testSetModePayloadWireLayout() throws {
        // LG Ultrawide 3440x1440@100Hz CVT-RB timing (546 MHz pixel clock)
        let timing = DL3VideoModeTiming(
            headId: 0,
            pixelFormat: 1,
            hActive: 3440,
            hBlank: 160,
            hSyncEndOffset: 80,
            hSyncWidth: 32,
            vActive: 1440,
            vBlank: 77,
            vSyncEndOffset: 13,
            vSyncWidth: 10,
            flags: 0x0100, // hSync positive
            pixelClockHz: 546_000_000
        )
        let msg = DL3RPCMessage.setMode(timing, seq: 3)
        let raw = msg.encode()
        XCTAssertEqual(raw.count, 22 + 52)
        XCTAssertEqual(raw[2], 0x22)
        XCTAssertEqual(raw[0x16], 0) // headId
        XCTAssertEqual(raw[0x17], 1) // pixelFormat
        // hActive = 3440 = 0x0d70 at +0x1a
        XCTAssertEqual(UInt16(raw[0x1a]) | (UInt16(raw[0x1b]) << 8), 3440)
        // vActive = 1440 = 0x05a0 at +0x22
        XCTAssertEqual(UInt16(raw[0x22]) | (UInt16(raw[0x23]) << 8), 1440)
        // refreshRateHz = 100 Hz at +0x2c
        XCTAssertEqual(UInt16(raw[0x2c]) | (UInt16(raw[0x2d]) << 8), 100)
        // ifbStridePixels = ceil(3440/128)*128 = 3456 at +0x2e
        XCTAssertEqual(UInt16(raw[0x2e]) | (UInt16(raw[0x2f]) << 8), 3456)
        // ifbHeightLines = 1440 at +0x30
        XCTAssertEqual(UInt16(raw[0x30]) | (UInt16(raw[0x31]) << 8), 1440)
        // constant 0x00ff0080 at +0x3a
        let magic = UInt32(raw[0x3a]) | (UInt32(raw[0x3b]) << 8) | (UInt32(raw[0x3c]) << 16) | (UInt32(raw[0x3d]) << 24)
        XCTAssertEqual(magic, 0x00ff_0080)
        // pixelClock10kHz = 546,000,000 / 10,000 = 54,600 at +0x46 (kHz / 10)
        let clk10k = UInt32(raw[0x46]) | (UInt32(raw[0x47]) << 8) | (UInt32(raw[0x48]) << 16) | (UInt32(raw[0x49]) << 24)
        XCTAssertEqual(clk10k, 54_600)

        // DL-6950 fixed 16 KiB IFB stride (0x4000) and height lines (0x6000)
        let dl6950Timing = DL3VideoModeTiming(
            headId: 0,
            pixelFormat: 1,
            hActive: 3440,
            hBlank: 160,
            hSyncEndOffset: 48,
            hSyncWidth: 32,
            vActive: 1440,
            vBlank: 41,
            vSyncEndOffset: 3,
            vSyncWidth: 10,
            flags: 0x0200,
            pixelClockHz: 319_750_000,
            ifbStridePixels: DL3VideoModeTiming.dl6950FixedStrideBytes,
            ifbHeightLines: DL3VideoModeTiming.dl6950HeightLines
        )
        let raw6950 = DL3RPCMessage.setMode(dl6950Timing, seq: 4).encode()
        XCTAssertEqual(UInt16(raw6950[0x2e]) | (UInt16(raw6950[0x2f]) << 8), 0x4000)
        XCTAssertEqual(UInt16(raw6950[0x30]) | (UInt16(raw6950[0x31]) << 8), 0x6000)
    }

    func testCVTRB60HzUsesModeSpecificBlankingAndPixelClocks() {
        let modes: [(width: UInt16, height: UInt16, vBlank: UInt16, pixelClock: UInt32)] = [
            (3440, 1440, 41, 319_750_000),
            (1920, 1080, 41, 140_000_000),
            (3840, 2160, 62, 533_250_000)
        ]
        for mode in modes {
            let timing = DL3VideoModeTiming.cvtRB60Hz(headId: 1, width: mode.width, height: mode.height)
            XCTAssertEqual(timing.headId, 1)
            XCTAssertEqual(timing.hActive, mode.width)
            XCTAssertEqual(timing.vActive, mode.height)
            XCTAssertEqual(timing.hBlank, 160)
            XCTAssertEqual(timing.vBlank, mode.vBlank)
            XCTAssertEqual(timing.pixelClockHz, mode.pixelClock)
            XCTAssertEqual(timing.refreshRateHz, 60)
            XCTAssertEqual(timing.ifbStridePixels, 0x4000)
            XCTAssertEqual(timing.ifbHeightLines, 0x6000)
            XCTAssertEqual(timing.pixelFormat, 2)
            XCTAssertEqual(timing.colorSpace, 8)
            XCTAssertEqual(timing.flags, 0x0600)
        }
    }

    func testQuery30AndSetHeadResources0x31WireLayout() {
        // Sample prefix from a DL-6950 (`0x17e9:0x6000`) Query30 (0x30) reply
        let q30 = Data([0x25, 0x04, 0xfe, 0x17, 0x02, 0x06, 0x18, 0x08, 0x01, 0x02, 0x01, 0x01])
        let alloc0 = DL3RPCMessage.headResourceAllocation(fromQuery30Payload: q30, headId: 0, headCount: 2)
        XCTAssertEqual(alloc0?.resourceParam, 0x06)
        XCTAssertEqual(alloc0?.start, 0x00)
        XCTAssertEqual(alloc0?.count, 0x01)

        let msg = DL3RPCMessage.setHeadResources(headId: 0, resourceParam: 0x06, start: 0x00, count: 0x01, seq: 7)
        let raw = msg.encode()
        XCTAssertEqual(raw[2], 0x31)
        XCTAssertEqual([UInt8](raw[22..<27]), [0x00, 0x00, 0x06, 0x00, 0x01])

        // Open OUT session on ch=0x10 must put 0x10 in byte[16] and 0x00 in byte[9]
        let open10 = DL3Packet.openOutSession(channelId: 0x10, sessionSeq: 0, epoch: 0).encode()
        XCTAssertEqual(open10[8], 0x00)
        XCTAssertEqual(open10[9], 0x00)
        XCTAssertEqual(open10[16], 0x10)
    }

    func testParseObservedDL6950VendorDescriptor0x5f() {
        // Standard DL-6950 (`0x17e9:0x6000`) vendor functional descriptor 0x5f
        let raw = Data([0x0c, 0x5f, 0x01, 0x00, 0x0a, 0x00, 0x04, 0x04, 0x01, 0x00, 0x04, 0x00])
        let desc = DL3VendorDescriptor.parse(raw)
        XCTAssertNotNil(desc)
        XCTAssertEqual(desc?.version, 0x0001)
        XCTAssertEqual(desc?.declaredLength, 10)
        XCTAssertEqual(desc?.tlvs.count, 1)
        XCTAssertEqual(desc?.tlvs.first?.tag, 0x04)
        XCTAssertEqual(desc?.tlvs.first?.value, Data([0x01, 0x00, 0x04, 0x00]))
    }

    func testDecodeRejectsTruncatedAndInvalidPackets() {
        XCTAssertThrowsError(try DL3Packet.decode(Data([0x00, 0x01]))) { err in
            XCTAssertEqual(err as? DL3ProtocolError, .packetTooShort(expectedAtLeast: 16, actual: 2))
        }
        var badType = Data(count: 16)
        badType[4] = 0x09
        XCTAssertThrowsError(try DL3Packet.decode(badType)) { err in
            XCTAssertEqual(err as? DL3ProtocolError, .unknownPacketType(0x09))
        }
        XCTAssertThrowsError(try DL3RPCMessage.decode(Data(count: 21))) { err in
            XCTAssertEqual(err as? DL3ProtocolError, .rpcMessageTooShort(actual: 21))
        }
    }

    func testEDIDSummaryParsesStandardBlock() {
        var edid = Data(count: 128)
        let hdr: [UInt8] = [0x00, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x00]
        edid.replaceSubrange(0..<8, with: hdr)
        // Manufacturer "GSM" (LG Electronics): G=7, S=19, M=13 -> (7<<10)|(19<<5)|13 = 0x1e6d
        edid[8] = 0x1e
        edid[9] = 0x6d
        edid[10] = 0x11
        edid[11] = 0x5b
        // DTD 0 at offset 54: 3440x1440, hBlank=160, vBlank=77, pixClk=546.00 MHz (54600 = 0xd548)
        edid[54] = 0x48
        edid[55] = 0xd5
        edid[56] = UInt8(3440 & 0xff)
        edid[57] = UInt8(160 & 0xff)
        edid[58] = UInt8(((3440 >> 8) << 4) | (160 >> 8))
        edid[59] = UInt8(1440 & 0xff)
        edid[60] = UInt8(77 & 0xff)
        edid[61] = UInt8(((1440 >> 8) << 4) | (77 >> 8))
        // Monitor name descriptor at slot 1 (offset 72)
        edid[72 + 3] = 0xfc
        let nameBytes = Array("LG ULTRAWIDE\n".utf8)
        edid.replaceSubrange((72 + 5)..<(72 + 5 + nameBytes.count), with: nameBytes)
        edid[126] = 1

        let summary = EDIDSummary.parse(edid)
        XCTAssertEqual(summary?.manufacturer, "GSM")
        XCTAssertEqual(summary?.productCode, 0x5b11)
        XCTAssertEqual(summary?.monitorName, "LG ULTRAWIDE")
        XCTAssertEqual(summary?.preferredWidth, 3440)
        XCTAssertEqual(summary?.preferredHeight, 1440)
        XCTAssertEqual(summary?.extensionBlocks, 1)
        XCTAssertNotNil(summary?.preferredRefreshHz)
        XCTAssertEqual(summary!.preferredRefreshHz!, 99.98, accuracy: 0.1)
    }

    func testEDIDSummaryIgnoresZeroDimensionDTD() {
        var edid = Data(count: 128)
        edid.replaceSubrange(0..<8, with: [0x00, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x00])
        edid[8] = 0x1e
        edid[9] = 0x6d
        // Malformed DTD 0 at offset 54: non-zero pixel clock (148.5 MHz), but hActive=0, vActive=0.
        edid[54] = 0x02
        edid[55] = 0x3a

        let onlyMalformed = EDIDSummary.parse(edid)
        XCTAssertNotNil(onlyMalformed)
        XCTAssertNil(onlyMalformed?.preferredWidth)
        XCTAssertNil(onlyMalformed?.preferredHeight)
        XCTAssertNil(onlyMalformed?.preferredRefreshHz)
        XCTAssertNil(onlyMalformed?.preferredTiming)

        // Add valid 1920x1080 DTD in slot 1 (offset 72); parser must skip slot 0 and pick slot 1.
        let off = 72
        edid[off] = 0x02
        edid[off + 1] = 0x3a // 14850 * 10 kHz = 148.5 MHz
        edid[off + 2] = UInt8(1920 & 0xff)
        edid[off + 3] = UInt8(280 & 0xff)
        edid[off + 4] = UInt8(((1920 >> 8) << 4) | (280 >> 8))
        edid[off + 5] = UInt8(1080 & 0xff)
        edid[off + 6] = UInt8(45 & 0xff)
        edid[off + 7] = UInt8(((1080 >> 8) << 4) | (45 >> 8))

        let fallback = EDIDSummary.parse(edid)
        XCTAssertEqual(fallback?.preferredWidth, 1920)
        XCTAssertEqual(fallback?.preferredHeight, 1080)
        XCTAssertEqual(fallback?.preferredTiming?.hActive, 1920)
        XCTAssertEqual(fallback?.preferredTiming?.vActive, 1080)
    }

    func testEDIDSummaryParsesCEAExtensionDTDsAndSelectsRefreshRatesWithinPixelClockLimit() throws {
        func writeDTD(
            into data: inout Data,
            offset off: Int,
            pixClk10k: Int,
            hActive: Int,
            hBlank: Int,
            vActive: Int,
            vBlank: Int
        ) {
            data[off] = UInt8(pixClk10k & 0xff)
            data[off + 1] = UInt8((pixClk10k >> 8) & 0xff)
            data[off + 2] = UInt8(hActive & 0xff)
            data[off + 3] = UInt8(hBlank & 0xff)
            data[off + 4] = UInt8(((hActive >> 8) << 4) | (hBlank >> 8))
            data[off + 5] = UInt8(vActive & 0xff)
            data[off + 6] = UInt8(vBlank & 0xff)
            data[off + 7] = UInt8(((vActive >> 8) << 4) | (vBlank >> 8))
        }

        // 256-byte EDID: Block 0 has 144Hz (exceeds 600 MHz cap!) + 100Hz; CEA-861 Block 1 has 85Hz + 1920x1080 (non-native).
        var edid = Data(count: 256)
        edid.replaceSubrange(0..<8, with: [0x00, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x00])
        edid[8] = 0x1e
        edid[9] = 0x6d
        edid[126] = 1

        // Slot 0: 3440x1440 @ ~144Hz (777.6 MHz -> exceeds 600 MHz DL-6950 cap)
        writeDTD(into: &edid, offset: 54, pixClk10k: 65_000, hActive: 3440, hBlank: 160, vActive: 1440, vBlank: 77)
        // Slot 1: 3440x1440 @ ~100Hz (546.0 MHz -> within 600 MHz cap)
        writeDTD(into: &edid, offset: 72, pixClk10k: 54_600, hActive: 3440, hBlank: 160, vActive: 1440, vBlank: 77)

        // CEA-861 Block 1 at offset 128: tag=0x02, rev=0x03, dtdOffset=4
        edid[128] = 0x02
        edid[129] = 0x03
        edid[130] = 4
        // CEA DTD 0: 3440x1440 @ ~85Hz (464.0 MHz)
        writeDTD(into: &edid, offset: 132, pixClk10k: 46_400, hActive: 3440, hBlank: 160, vActive: 1440, vBlank: 77)
        // CEA DTD 1: 1920x1080 @ 60Hz (non-native -> must be excluded from nativeTimings)
        writeDTD(into: &edid, offset: 150, pixClk10k: 14_850, hActive: 1920, hBlank: 280, vActive: 1080, vBlank: 45)

        let summary = try XCTUnwrap(EDIDSummary.parse(edid))
        XCTAssertEqual(summary.nativeTimings.map(\.refreshRateHz), [119, 100, 85])

        // Available timings filter out >600 MHz (119Hz @ 650MHz) and guarantee a 60Hz CVT-RB fallback.
        let available = summary.availableNativeTimings(headId: 0)
        XCTAssertEqual(available.map(\.refreshRateHz), [100, 85, 60])

        // Auto skips the >600 MHz preferred DTD and picks the highest valid EDID timing (100Hz).
        let autoTiming = try XCTUnwrap(summary.selectTiming(preferredRefreshHz: nil))
        XCTAssertEqual(autoTiming.refreshRateHz, 100)
        XCTAssertEqual(autoTiming.pixelClockHz, 546_000_000)

        // Explicit 85Hz selects the exact CEA-861 DTD timing.
        let timing85 = try XCTUnwrap(summary.selectTiming(preferredRefreshHz: 85))
        XCTAssertEqual(timing85.refreshRateHz, 85)
        XCTAssertEqual(timing85.pixelClockHz, 464_000_000)

        // Explicit 60Hz falls back cleanly to verified 60Hz CVT-RB when EDID didn't include a 60Hz DTD.
        let timing60 = try XCTUnwrap(summary.selectTiming(preferredRefreshHz: 60))
        XCTAssertEqual(timing60.refreshRateHz, 60)
        XCTAssertEqual(timing60.pixelClockHz, 319_750_000)

        // maxRefreshHz caps both Auto and explicit high-Hz requests (e.g. RawRect 60Hz cap).
        let cappedAuto = try XCTUnwrap(summary.selectTiming(preferredRefreshHz: nil, maxRefreshHz: 60))
        XCTAssertEqual(cappedAuto.refreshRateHz, 60)
        let cappedExplicit = try XCTUnwrap(summary.selectTiming(preferredRefreshHz: 100, maxRefreshHz: 60))
        XCTAssertEqual(cappedExplicit.refreshRateHz, 60)

        // maxPixelClockHz is also enforced on the 60Hz CVT-RB fallback (no uncapped bypass).
        XCTAssertNil(summary.selectTiming(preferredRefreshHz: 60, maxPixelClockHz: 100_000_000))
    }

    func testEDIDSummaryRejectsInterlacedAndDegenerateDTDsAndPrefersLowerClockDuplicate() throws {
        var edid = Data(count: 256)
        edid.replaceSubrange(0..<8, with: [0x00, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x00])
        edid[8] = 0x1e
        edid[9] = 0x6d
        edid[126] = 1

        // Slot 0: degenerate DTD with zero blanking (would compute ~73 kHz -> must be ignored).
        edid[54] = 0x30; edid[55] = 0x75 // 300 MHz
        edid[56] = 64; edid[57] = 0; edid[58] = 0
        edid[59] = 64; edid[60] = 0; edid[61] = 0

        // Slot 1: interlaced 1920x540i DTD (byte 17 bit 7 set -> must be ignored).
        edid[72] = 0x02; edid[73] = 0x3a
        edid[74] = UInt8(1920 & 0xff); edid[75] = UInt8(280 & 0xff)
        edid[76] = UInt8(((1920 >> 8) << 4) | (280 >> 8))
        edid[77] = UInt8(540 & 0xff); edid[78] = 22
        edid[79] = UInt8((540 >> 8) << 4)
        edid[72 + 17] = 0x80 // interlaced flag

        // CEA-861 Block 1: two 3440x1440@100Hz DTDs — first high-clock (>600 MHz), second reduced-blanking (546 MHz).
        edid[128] = 0x02; edid[129] = 0x03; edid[130] = 4
        // CEA DTD 0: 3440x1440 with wide blanking (hBlank=560, vBlank=160, pixClk=640 MHz -> 100Hz, >600 MHz)
        edid[132] = UInt8(64_000 & 0xff); edid[133] = UInt8(64_000 >> 8)
        edid[134] = UInt8(3440 & 0xff); edid[135] = UInt8(560 & 0xff)
        edid[136] = UInt8(((3440 >> 8) << 4) | (560 >> 8))
        edid[137] = UInt8(1440 & 0xff); edid[138] = UInt8(160 & 0xff)
        edid[139] = UInt8(((1440 >> 8) << 4) | (160 >> 8))
        // CEA DTD 1: 3440x1440 reduced blanking (hBlank=160, vBlank=77, pixClk=546 MHz -> 100Hz, <=600 MHz)
        edid[150] = UInt8(54_600 & 0xff); edid[151] = UInt8(54_600 >> 8)
        edid[152] = UInt8(3440 & 0xff); edid[153] = UInt8(160 & 0xff)
        edid[154] = UInt8(((3440 >> 8) << 4) | (160 >> 8))
        edid[155] = UInt8(1440 & 0xff); edid[156] = UInt8(77 & 0xff)
        edid[157] = UInt8(((1440 >> 8) << 4) | (77 >> 8))

        let summary = try XCTUnwrap(EDIDSummary.parse(edid))
        // Block 0 had only degenerate/interlaced DTDs -> falls back to CEA-861 native 3440x1440.
        XCTAssertEqual(summary.preferredWidth, 3440)
        XCTAssertEqual(summary.preferredHeight, 1440)
        // Lower-clock 546 MHz DTD wins deduplication so 100Hz survives the 600 MHz cap.
        let available = summary.availableNativeTimings()
        XCTAssertEqual(available.map(\.refreshRateHz), [100, 60])
        XCTAssertEqual(available.first?.pixelClockHz, 546_000_000)
    }

    func testPacketMetaAndRPCHeaderExtraNormalizeSlicesAndWrongLengths() throws {
        var pkt = DL3Packet(type: .data, payload: Data(repeating: 0xaa, count: 16))

        // Mutate meta with a non-zero startIndex slice
        let metaBacking = Data([0xff, 0xee, 0x01, 0x02, 0x21, 0x04, 0x07, 0xdd])
        let metaSlice = metaBacking[2..<7]
        XCTAssertEqual(metaSlice.startIndex, 2)
        pkt.meta = metaSlice
        XCTAssertEqual(pkt.meta.startIndex, 0)
        XCTAssertEqual(pkt.meta.count, 5)
        XCTAssertEqual(pkt.sessionByteValue, 0x21)
        XCTAssertEqual(pkt.padByteCount, 0x07)
        let encodedPkt = pkt.encode()
        XCTAssertEqual(encodedPkt[8], 0x21)
        XCTAssertEqual(encodedPkt[10], 0x07)

        // Mutate meta with too-short and too-long Data
        pkt.meta = Data([0x11, 0x22])
        XCTAssertEqual(pkt.meta, Data([0x11, 0x22, 0x00, 0x00, 0x00]))
        XCTAssertEqual(pkt.sessionByteValue, 0x00)
        XCTAssertEqual(pkt.padByteCount, 0x00)

        pkt.meta = Data([0x01, 0x02, 0x33, 0x04, 0x05, 0x06, 0x07])
        XCTAssertEqual(pkt.meta.count, 5)
        XCTAssertEqual(pkt.sessionByteValue, 0x33)
        XCTAssertEqual(pkt.padByteCount, 0x05)

        // Mutate DL3RPCMessage.headerExtra with a non-zero startIndex slice
        var msg = DL3RPCMessage(opcode: .getDeviceInfo, sequence: 9)
        var extraBacking = Data(repeating: 0x00, count: 20)
        extraBacking[3 + 14] = 0x0b
        extraBacking[3 + 15] = 0x00
        let extraSlice = extraBacking[3..<19]
        XCTAssertEqual(extraSlice.startIndex, 3)
        msg.headerExtra = extraSlice
        XCTAssertEqual(msg.headerExtra.startIndex, 0)
        XCTAssertEqual(msg.headerExtra.count, 16)
        XCTAssertEqual(msg.replyStatus, 0x000b)
        let encodedMsg = msg.encode()
        XCTAssertEqual(encodedMsg[20], 0x0b)
        XCTAssertEqual(encodedMsg[21], 0x00)

        // Mutate headerExtra with too-short and too-long Data
        msg.headerExtra = Data([0xaa, 0xbb])
        XCTAssertEqual(msg.headerExtra.count, 16)
        XCTAssertEqual(msg.headerExtra.startIndex, 0)
        XCTAssertEqual(msg.replyStatus, 0)

        var oversizedExtra = Data(repeating: 0x00, count: 24)
        oversizedExtra[14] = 0x34
        oversizedExtra[15] = 0x12
        msg.headerExtra = oversizedExtra
        XCTAssertEqual(msg.headerExtra.count, 16)
        XCTAssertEqual(msg.replyStatus, 0x1234)

        // Verify cursor RPC builders mask headId with & 7 instead of trapping on headId >= 8
        let img = DL3RPCMessage.setCursorImage(headId: 8, byteOffset: 0, chunk: Data([1, 2]), seq: 1)
        let cfg = DL3RPCMessage.setCursorConfig(headId: 9, width: 64, height: 64, format: 1, seq: 2)
        let pos = DL3RPCMessage.setCursorPosition(headId: 10, x: 10, y: 20, visible: true, seq: 3)
        XCTAssertEqual(img.payload[0], 1 << 0)
        XCTAssertEqual(cfg.payload[0], 1 << 1)
        XCTAssertEqual(pos.payload[0], 1 << 2)
    }

    func testDecodeHandlesTruncatedInvalidAndCoalescedFrames() throws {
        // 1. Truncated DL3Packet (declared length exceeds available bytes)
        let validRpc = DL3RPCMessage.getEdid(outputId: 0, seq: 5).encode()
        let fullPkt = DL3Packet.rpcDataOut(payload: validRpc, sessionByte: 0x21).encode()
        let truncatedPkt = fullPkt.prefix(fullPkt.count - 4)
        XCTAssertThrowsError(try DL3Packet.decode(truncatedPkt)) { err in
            XCTAssertEqual(
                err as? DL3ProtocolError,
                .packetTooShort(expectedAtLeast: fullPkt.count, actual: truncatedPkt.count)
            )
        }

        // 2. Invalid DL3Packet declaredLen < lengthHeaderBias + extOffset
        var badDeclLen = Data(count: 16)
        badDeclLen[2] = 4 // declaredLen = 4 < 12
        badDeclLen[4] = DL3PacketType.data.rawValue
        XCTAssertThrowsError(try DL3Packet.decode(badDeclLen)) { err in
            XCTAssertEqual(err as? DL3ProtocolError, .packetTooShort(expectedAtLeast: 16, actual: 8))
        }

        // 3. Coalesced DL3Packets in a single USB read buffer
        let asyncEvent = DL3RPCMessage(opcode: 0x0089, sequence: 0, payload: Data([0x01, 0x02]))
        let pkt1Wire = DL3Packet.rpcDataOut(payload: asyncEvent.encode(), sessionByte: 0x21).encode()
        let replyMsg = DL3RPCMessage(opcode: .getDeviceInfo, sequence: 42, payload: Data([0xde, 0xad, 0xbe, 0xef]))
        let pkt2Wire = DL3Packet.rpcDataOut(payload: replyMsg.encode(), sessionByte: 0x21).encode()
        var coalesced = Data()
        coalesced.append(pkt1Wire)
        coalesced.append(pkt2Wire)

        let decoded1 = try DL3Packet.decode(coalesced)
        XCTAssertEqual(decoded1.wireByteCount, pkt1Wire.count)
        let parsed1 = try DL3RPCMessage.decode(decoded1.unpaddedPayload)
        XCTAssertEqual(parsed1, asyncEvent)

        let secondSlice = coalesced[decoded1.wireByteCount..<coalesced.endIndex]
        XCTAssertEqual(secondSlice.startIndex, pkt1Wire.count)
        let decoded2 = try DL3Packet.decode(secondSlice)
        XCTAssertEqual(decoded2.wireByteCount, pkt2Wire.count)
        let parsed2 = try DL3RPCMessage.decode(decoded2.unpaddedPayload)
        XCTAssertEqual(parsed2, replyMsg)

        // 4. Truncated DL3RPCMessage (lengthField + 2 > raw.count)
        let rpcWire = replyMsg.encode()
        let truncatedRpc = rpcWire.prefix(rpcWire.count - 1)
        XCTAssertThrowsError(try DL3RPCMessage.decode(truncatedRpc)) { err in
            XCTAssertEqual(err as? DL3ProtocolError, .rpcMessageTooShort(actual: truncatedRpc.count))
        }

        // 5. Invalid DL3RPCMessage (lengthField < 20)
        var shortLenRpc = Data(count: 22)
        shortLenRpc[0] = 10 // lengthField = 10 < 20
        XCTAssertThrowsError(try DL3RPCMessage.decode(shortLenRpc)) { err in
            XCTAssertEqual(err as? DL3ProtocolError, .rpcMessageTooShort(actual: 12))
        }

        // 6. DL3RPCMessage with trailing padding bytes decodes exact payload length
        var paddedRpc = rpcWire
        paddedRpc.append(contentsOf: [0x00, 0x00, 0x00, 0x00])
        let decodedPadded = try DL3RPCMessage.decode(paddedRpc)
        XCTAssertEqual(decodedPadded, replyMsg)
    }

    func testWriteDataOutMatchesRpcDataOutEncodeByteForByte() throws {
        let lengths = [0, 1, 15, 16, 17, 4064]
        let sessions: [UInt8] = [0x00, 0x22, 0xff]
        let sentinel: UInt8 = 0xaa
        let scratchCapacity = 4096
        let scratch = UnsafeMutableRawPointer.allocate(byteCount: scratchCapacity, alignment: 4096)
        defer { scratch.deallocate() }

        for sessionByte in sessions {
            for length in lengths {
                var payload = Data(count: length)
                for idx in 0..<length {
                    payload[idx] = UInt8((idx * 37 + Int(sessionByte) + 1) & 0xff)
                }

                let expected = DL3Packet.rpcDataOut(payload: payload, sessionByte: sessionByte).encode()
                memset(scratch, Int32(sentinel), scratchCapacity)
                let written = DL3Packet.writeDataOut(payload: payload, sessionByte: sessionByte, into: scratch)

                XCTAssertEqual(written, expected.count, "length=\(length), session=\(sessionByte)")
                let actual = Data(bytes: scratch, count: written)
                XCTAssertEqual(actual, expected, "length=\(length), session=\(sessionByte)")
                if written < scratchCapacity {
                    let trailingByte = scratch.load(fromByteOffset: written, as: UInt8.self)
                    XCTAssertEqual(trailingByte, sentinel, "writeDataOut overran destination for length=\(length)")
                }

                let decoded = try DL3Packet.decode(actual)
                XCTAssertEqual(decoded.type, .data)
                XCTAssertEqual(decoded.sessionByteValue, sessionByte)
                XCTAssertEqual(decoded.unpaddedPayload, payload)
            }
        }

        // Also verify non-zero startIndex Data slices produce identical output.
        let backing = Data([0xde, 0xad, 0x11, 0x22, 0x33, 0x44, 0x55, 0xbe, 0xef])
        let slice = backing[2..<7]
        XCTAssertEqual(slice.startIndex, 2)
        let expectedSlice = DL3Packet.rpcDataOut(payload: slice, sessionByte: 0x25).encode()
        memset(scratch, Int32(sentinel), 64)
        let writtenSlice = DL3Packet.writeDataOut(payload: slice, sessionByte: 0x25, into: scratch)
        XCTAssertEqual(writtenSlice, expectedSlice.count)
        XCTAssertEqual(Data(bytes: scratch, count: writtenSlice), expectedSlice)
    }
}
