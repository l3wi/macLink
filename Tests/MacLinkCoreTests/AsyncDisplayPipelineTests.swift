import CoreGraphics
import Dispatch
import Foundation
import Metal
import XCTest
@testable import MacLinkCore

final class AsyncDisplayPipelineTests: XCTestCase {
    func testHeapAlignsAndWrapsAtExactAndPartialBoundaries() {
        let base: UInt32 = 0x0400_0000
        var heap = DL3IFBHeapAllocator(baseOffset: base, capacityBytes: 16)
        XCTAssertEqual(heap.allocate(byteCount: 1), base)
        XCTAssertEqual(heap.allocate(byteCount: 4), base + 4)
        XCTAssertEqual(heap.allocate(byteCount: 8), base + 8)
        XCTAssertEqual(heap.allocate(byteCount: 5), base)
        XCTAssertEqual(heap.allocate(byteCount: 4), base + 8)
        XCTAssertEqual(heap.allocate(byteCount: 5), base) // Four trailing bytes are not enough.
    }

    func testHeapAlignmentDoesNotCrossEndOfAddressSpace() {
        var heap = DL3IFBHeapAllocator(baseOffset: 0xffff_fff7, capacityBytes: 9)
        XCTAssertEqual(heap.allocate(byteCount: 4), 0xffff_fff8)
        XCTAssertEqual(heap.allocate(byteCount: 3), 0xffff_fffc)
        XCTAssertEqual(heap.allocate(byteCount: 8), 0xffff_fff8)
    }

    func testBringUpUsesExactRPCAndVideoSessionOrder() throws {
        let sink = MockDL3VideoSink()
        try DL3DoubleBufferDriver().bringUpDisplay(
            sink: sink, outputId: 3, headId: 0, timing: timing, encoder: MockFrameEncoder()
        )

        let calls = sink.events
        guard calls.count == 14 else { return XCTFail("Expected 12 RPCs, one video open (ch 0x00) and one video write") }
        let requests = calls.prefix(12).compactMap { event -> DL3RPCMessage? in
            if case let .rpc(request) = event { return request }
            return nil
        }
        XCTAssertEqual(requests.map(\.opcode), [0x30, 0x31, 0x0b, 0x40, 0x2a, 0x4c, 0x4b, 0x23, 0x22, 0x28, 0x2e, 0x2f])
        XCTAssertEqual(requests.map(\.payload), [
            Data(), Data([0, 0, 6, 0, 1]), Data([1]), Data([3, 0]),
            Data([3, 1]), Data([3, 1]), Data([3, 1]), Data([3, 0]),
            Data([
                0x00, 0x02, 0x00, 0x00, 0x70, 0x0d, 0xa0, 0x00,
                0x30, 0x00, 0x20, 0x00, 0xa0, 0x05, 0x29, 0x00,
                0x03, 0x00, 0x0a, 0x00, 0x00, 0x06, 0x64, 0x00,
                0x00, 0x40, 0x00, 0x60, 0x00, 0x00, 0x00, 0x00,
                0x00, 0x00, 0x00, 0x00, 0x80, 0x00, 0xff, 0x00,
                0x3e, 0x00, 0x00, 0x00, 0x00, 0x00, 0x08, 0x00,
                0x48, 0xd5, 0x00, 0x00
            ]),
            Data([0, 0]), Data([0, 0]), Data([0, 0])
        ])

        // DL-6950 maps all video blocks onto ch 0x00 with initial session epoch 1.
        XCTAssertEqual(calls[12], .open(channelId: 0x00, sessionSeq: 2, epoch: 1))
        guard case let .write(write) = calls[13] else { return XCTFail("Missing video stream initialization") }
        XCTAssertEqual(write.baseChannel, 0x00)
        XCTAssertEqual(write.blocks.map(\.opcode.rawValue), [0x08, 0x0b, 0x07, 0x0a, 0x0d, 0x0d, 0x0d, 0x0d, 0x0d, 0x04])
        XCTAssertEqual(write.blocks.dropFirst().first?.body, Data([
            0x09, 0x0a, 0x08, 0x08, 0, 1, 0, 0x70, 0x0d, 0xa0, 0x05, 0, 0x40,
            1, 0, 0x70, 0x0d, 0xa0, 0x05, 0, 0x40, 0, 2
        ]))
        XCTAssertEqual(write.blocks.last?.body, Data([0, 0, 0, 0, 0, 0, 0, 0, 2]))
    }

    func testBringUpStopsOnRejectedRPCAndUsesSharedResourcesForHeadOne() {
        let resources = Data([0xff, 0x25, 0x04, 0xfe, 0x17, 0x02, 0x06, 0x18, 0x08, 0x04]).dropFirst()
        let sink = MockDL3VideoSink(query30Payload: resources, rejectedOpcode: 0x23)
        XCTAssertThrowsError(try DL3DoubleBufferDriver().bringUpDisplay(
            sink: sink, outputId: 2, headId: 1, timing: timing, encoder: MockFrameEncoder()
        )) { error in
            XCTAssertEqual(error as? DL3DisplayPipelineError, .rpcRejected(opcode: 0x23, status: 0x06))
        }
        let events = sink.events
        XCTAssertEqual(events.count, 8)
        guard case let .rpc(allocate)? = events.dropFirst().first else { return XCTFail("Missing head allocation") }
        XCTAssertEqual(allocate.opcode, 0x31)
        XCTAssertEqual(allocate.payload, Data([1, 0, 6, 4, 4]))
    }

    func testBringUpRejectsTruncatedResourceReplyBeforeEnablingDevice() {
        let sink = MockDL3VideoSink(query30Payload: Data(count: 8))
        XCTAssertThrowsError(try DL3DoubleBufferDriver().bringUpDisplay(
            sink: sink, outputId: 0, headId: 0, timing: timing, encoder: MockFrameEncoder()
        )) { error in
            XCTAssertEqual(error as? DL3DisplayPipelineError, .shortQuery30Reply(byteCount: 8))
        }
        let events = sink.events
        XCTAssertEqual(events.count, 1)
        guard case let .rpc(request)? = events.first else { return XCTFail("Missing resource query") }
        XCTAssertEqual(request.opcode, 0x30)
    }

    func testBankSizeRoundsUpToAvoid4KOverlap() {
        XCTAssertEqual(DL3DoubleBufferDriver.bankSize(strideBytes: 16_384, heightLines: 1440), 0x0200_0000)
        XCTAssertEqual(DL3DoubleBufferDriver.bankSize(strideBytes: 16_384, heightLines: 2048), 0x0200_0000)
        XCTAssertEqual(DL3DoubleBufferDriver.bankSize(strideBytes: 16_384, heightLines: 2160), 0x0300_0000)
    }

    func testBankSizeClampsOnUInt32Overflow() {
        XCTAssertEqual(DL3DoubleBufferDriver.bankSize(strideBytes: .max, heightLines: .max), UInt32.max)
    }

    func testBuildFrameBlocksHandlesDataSlicesAndSkipsEmptySubsequentPayloads() {
        let driver = DL3DoubleBufferDriver()

        // RawRect with Data slice (startIndex > 0) + empty & 1-byte subsequent payloads.
        let rawStorage = Data([0xaa, 0xbb, 0x03, 0x11, 0x22, 0x33, 0x44])
        let rawSlice = rawStorage.dropFirst(2)
        XCTAssertEqual(rawSlice.startIndex, 2)
        let rawBlocks = driver.buildFrameBlocks(tileGroups: [
            PipelineTileGroup(tileX: 8, tileY: 4, widthTiles: 1, heightTiles: 1, payload: rawSlice),
            PipelineTileGroup(tileX: 16, tileY: 4, widthTiles: 1, heightTiles: 1, payload: Data()),
            PipelineTileGroup(tileX: 24, tileY: 4, widthTiles: 1, heightTiles: 1, payload: Data([0x03]))
        ])
        XCTAssertEqual(rawBlocks.map(\.opcode.rawValue), [0x03, 0x05, 0x04, 0x0c])
        XCTAssertEqual(rawBlocks.first, .rawRect(
            posX: 8, posY: 4, width: 1, height: 1, pixelFormat: 0x01,
            pixels: Data([0x11, 0x22, 0x33, 0x44])
        ))

        // Type-2 with Data slice (startIndex > 0) + empty & 1-byte subsequent payloads.
        let type2Storage = Data([0xde, 0xad, 0xbe, 0x40, 0x55, 0x66, 0x77])
        let type2Slice = type2Storage.dropFirst(3)
        XCTAssertEqual(type2Slice.startIndex, 3)
        let type2Blocks = driver.buildFrameBlocks(tileGroups: [
            PipelineTileGroup(tileX: 0, tileY: 0, widthTiles: 0, heightTiles: 0, payload: type2Slice),
            PipelineTileGroup(tileX: 0, tileY: 0, widthTiles: 0, heightTiles: 0, payload: Data()),
            PipelineTileGroup(tileX: 0, tileY: 0, widthTiles: 0, heightTiles: 0, payload: Data([0x40]))
        ])
        XCTAssertEqual(type2Blocks.map(\.opcode.rawValue), [0x40, 0x05, 0x04, 0x0c])
        XCTAssertEqual(type2Blocks.first, DL3DataBlock(opcode: .codec4TileGroup, body: Data([0x55, 0x66, 0x77])))

        // Overflowing widthTiles * heightTiles * 4 must not trap.
        let overflowGroup = PipelineTileGroup(
            tileX: 0, tileY: 0, widthTiles: Int.max / 2, heightTiles: 4,
            payload: Data([0x03, 0x01, 0x02, 0x03, 0x04])
        )
        let overflowBlocks = driver.buildFrameBlocks(tileGroups: [overflowGroup])
        XCTAssertEqual(overflowBlocks.map(\.opcode.rawValue), [0x80, 0x04, 0x05, 0x04, 0x0c])
    }

    func test4KBringUpKeepsScratchOutsideBothBanks() throws {
        let sink = MockDL3VideoSink()
        let driver = DL3DoubleBufferDriver()
        try driver.bringUpDisplay(
            sink: sink,
            outputId: 0,
            headId: 0,
            timing: .cvtRB60Hz(width: 3840, height: 2160),
            encoder: MockFrameEncoder()
        )

        XCTAssertEqual(sink.writes.first?.blocks.last, .blitTileGroup(flags: 0, ifbAddress: 0, tileParam: 0x0300_0000))
        let group = PipelineTileGroup(tileX: 2, tileY: 1, widthTiles: 2, heightTiles: 1, payload: Data([0x40, 0x51, 0xaa, 0xbb]))
        let blocks = driver.buildFrameBlocks(tileGroups: [group])
        XCTAssertEqual(blocks.first, .storeBlock(ifbAddress: 0x0600_0000, payload: group.payload))

        driver.reset()
        XCTAssertEqual(driver.buildFrameBlocks(tileGroups: [group]), blocks)
    }

    func testFramesStoreBlitPresentSwapAndFenceAcrossThreeFrames() {
        let driver = DL3DoubleBufferDriver(heap: .init(capacityBytes: 16))
        let group = PipelineTileGroup(tileX: 0x020a, tileY: 0x0104, widthTiles: 2, heightTiles: 1, payload: Data([0x40, 0x51, 0xaa, 0xbb]))
        let offsets: [UInt8] = [0, 8, 0] // The stored two-byte length makes a four-byte group consume eight bytes.
        let presentBanks: [UInt8] = [0, 1, 0]
        for (index, offset) in offsets.enumerated() {
            let blocks = driver.buildFrameBlocks(tileGroups: [group])
            let bank = presentBanks[index]
            let seq = UInt8(index + 1)
            XCTAssertEqual(blocks.map(\.opcode.rawValue), [0x80, 0x04, 0x05, 0x04, 0x0c])
            XCTAssertEqual(blocks.map(\.body), [
                Data([0, offset, 0, 0, 4, 6, 0, 0x40, 0x51, 0xaa, 0xbb, 0, 0]),
                Data([1, offset, 0, 0, 4, 0x0a, 0x02, 0x04, 0x01]),
                Data([bank, 0, 0, 0, bank * 2, 0, seq]),
                Data([1 - bank, 0, 0, 0, (1 - bank) * 2, 0, 0, 0, bank * 2]),
                Data([0, seq, 0])
            ])
        }
    }

    func testInlineType2AndRawRectAlternateBanksAndReset() {
        let rawRect = PipelineTileGroup(tileX: 8, tileY: 4, widthTiles: 1, heightTiles: 1, payload: Data([0x03, 0x11, 0x22, 0x33, 0x44]))
        for (group, opcode): (PipelineTileGroup, UInt8) in [(type2Group, 0x40), (rawRect, 0x03)] {
            let driver = DL3DoubleBufferDriver(bankSize: 0x0300_0000)
            let banks: [UInt8] = [0, 1, 0]
            for (index, bank) in banks.enumerated() {
                let seq = UInt8(index + 1)
                let blocks = driver.buildFrameBlocks(tileGroups: [group])
                XCTAssertEqual(blocks.map(\.opcode.rawValue), [opcode, 0x05, 0x04, 0x0c])
                XCTAssertEqual(blocks.dropFirst().map(\.body), [
                    Data([bank, 0, 0, 0, bank * 3, 0, seq]),
                    Data([1 - bank, 0, 0, 0, (1 - bank) * 3, 0, 0, 0, bank * 3]),
                    Data([0, seq, 0])
                ])
                XCTAssertTrue(driver.buildFrameBlocks(tileGroups: []).isEmpty)
            }

            driver.reset()
            let blocks = driver.buildFrameBlocks(tileGroups: [group])
            XCTAssertEqual(blocks.dropFirst().map(\.body), [
                Data([0, 0, 0, 0, 0, 0, 1]),
                Data([1, 0, 0, 0, 3, 0, 0, 0, 0]),
                Data([0, 1, 0])
            ])
        }
    }

    func testPresentSequenceWrapsWithoutTruncatingFenceID() {
        let driver = DL3DoubleBufferDriver()
        let group = type2Group
        for _ in 1..<256 {
            _ = driver.buildFrameBlocks(tileGroups: [group])
        }
        let blocks = driver.buildFrameBlocks(tileGroups: [group])
        XCTAssertEqual(blocks.first(where: { $0.opcode == .presentFrame })?.body.last, 0)
        XCTAssertEqual(blocks.last, DL3DataBlock(opcode: .frameSync, body: Data([0, 0, 1])))
    }

    func testCursorRPCsUseHeadMaskSignedCoordinatesAndVisibility() throws {
        let sink = MockDL3VideoSink()
        let driver = DL3DoubleBufferDriver()
        try driver.setCursorConfig(sink: sink, headId: 1, width: 0x0140, height: 0x0210, format: 2)
        try driver.updateCursorPosition(sink: sink, headId: 1, x: -2, y: 0x0123, visible: true)
        try driver.updateCursorPosition(sink: sink, headId: 0, x: 0x0345, y: -1, visible: false)
        let requests = sink.events.compactMap { event -> DL3RPCMessage? in
            if case let .rpc(request) = event { return request }
            return nil
        }
        XCTAssertEqual(requests.map(\.opcode), [0x42, 0x43, 0x43])
        XCTAssertEqual(requests.map(\.payload), [
            Data([2, 0, 0x40, 0x01, 0x10, 0x02, 2]),
            Data([2, 1, 0xfe, 0xff, 0x23, 0x01]),
            Data([1, 0, 0x45, 0x03, 0xff, 0xff])
        ])
    }

    func testQueueSkipsEmptyFramesWithoutAdvancingBanks() throws {
        let texture = try makeTexture()
        let sink = MockDL3VideoSink()
        let queue = DL3AsyncTransferQueue(sink: sink, encoder: MockFrameEncoder())
        let damage = [CGRect(x: 8, y: 0, width: 8, height: 8)]

        for dirtyRects in [damage, [], damage] {
            XCTAssertTrue(queue.enqueueFrame(texture: texture, dirtyRects: dirtyRects, width: 64, height: 8))
            guard completes({ queue.drain() }) else { return XCTFail("The queue did not drain") }
        }

        let writes = sink.writes
        XCTAssertEqual(writes.map { $0.blocks.first(where: { $0.opcode == .presentFrame })?.body }, [
            Data([0, 0, 0, 0, 0, 0, 1]),
            Data([1, 0, 0, 0, 2, 0, 2])
        ])
        XCTAssertEqual(writes.map { $0.blocks.last?.body }, [Data([0, 1, 0]), Data([0, 2, 0])])
    }

    func testQueueBoundsWorkAndCoalescesLatestFrameWithoutLosingDamage() throws {
        let texture = try makeTexture()
        let gate = FirstWriteGate()
        defer { gate.release() }
        let sink = MockDL3VideoSink(beforeWrite: { if $0 == 0 { try gate.hold() } })
        let queue = DL3AsyncTransferQueue(sink: sink, encoder: MockFrameEncoder(), maxInFlight: 2)

        XCTAssertTrue(enqueue(tileX: 1, on: queue, texture: texture))
        try gate.waitForWrite()
        for tileX in 2...5 {
            XCTAssertTrue(enqueue(tileX: tileX, on: queue, texture: texture))
        }
        let blocked = queue.metrics
        XCTAssertEqual(blocked.framesSubmitted, 5)
        XCTAssertEqual(blocked.framesSent, 0)
        XCTAssertEqual(blocked.framesDropped, 2)
        XCTAssertEqual(blocked.bytesSent, 0)
        XCTAssertEqual(blocked.effectiveFPS, 0)
        XCTAssertEqual(sink.writes.count, 1)

        gate.release()
        guard completes({ queue.drain(); queue.stop(); queue.stop() }) else {
            return XCTFail("The queue did not drain and stop")
        }
        let writes = sink.writes
        XCTAssertEqual(writes.map(\.baseChannel), [0, 0, 0])
        XCTAssertEqual(writes.map { write in
            write.blocks.filter { $0.opcode == .storeBlock }.map { Array($0.body.dropFirst(7).prefix(3)) }
        }, [
            [[0x40, 1, 1]],
            [[0x40, 2, 1]],
            [[0x40, 5, 1], [0x40, 3, 2]] // Newest texture, with damage from frames 3 and 4 as a stripe.
        ])
        XCTAssertEqual(writes.map { $0.blocks.last?.body }, [Data([0, 1, 0]), Data([0, 2, 0]), Data([0, 3, 0])])
        let metrics = queue.metrics
        XCTAssertEqual(metrics.framesSubmitted, 5)
        XCTAssertEqual(metrics.framesSent, 3)
        XCTAssertEqual(metrics.framesDropped, 2)
        XCTAssertEqual(metrics.bytesSent, 544) // Two five-block frames and one seven-block frame, 32 wire bytes per block.
        XCTAssertGreaterThan(metrics.lastEncodeMs, 0)
        XCTAssertGreaterThan(metrics.lastUSBMs, 0)
        XCTAssertGreaterThan(metrics.effectiveFPS, 0)
        XCTAssertTrue(metrics.effectiveFPS.isFinite)
        XCTAssertNil(queue.lastError)
        XCTAssertFalse(enqueue(tileX: 6, on: queue, texture: texture))
        XCTAssertEqual(queue.metrics, metrics)
    }

    func testQueueStopsOnFailedWriteAndReleasesScheduledAndPendingFrames() throws {
        let texture = try makeTexture()
        let gate = FirstWriteGate()
        defer { gate.release() }
        let sink = MockDL3VideoSink(beforeWrite: { _ in
            try gate.hold()
            throw MockTransferError.disconnected
        })
        let queue = DL3AsyncTransferQueue(sink: sink, encoder: MockFrameEncoder(), maxInFlight: 2)

        XCTAssertTrue(enqueue(tileX: 1, on: queue, texture: texture))
        try gate.waitForWrite()
        XCTAssertTrue(enqueue(tileX: 2, on: queue, texture: texture))
        XCTAssertTrue(enqueue(tileX: 3, on: queue, texture: texture))
        gate.release()
        guard completes({ queue.drain() }) else { return XCTFail("Failed write left frames outstanding") }

        XCTAssertEqual(queue.lastError as? MockTransferError, .disconnected)
        XCTAssertEqual(sink.writes.count, 1)
        XCTAssertEqual(queue.metrics.framesSubmitted, 3)
        XCTAssertEqual(queue.metrics.framesSent, 0)
        XCTAssertEqual(queue.metrics.framesDropped, 3)
        XCTAssertEqual(queue.metrics.bytesSent, 0)
        XCTAssertFalse(enqueue(tileX: 4, on: queue, texture: texture))
        XCTAssertTrue(completes { queue.stop() })
    }

    func testRecoverDamageIgnoresNaNAndZeroRects() throws {
        let texture = try makeTexture()
        let gate = FirstWriteGate()
        defer { gate.release() }
        let sink = MockDL3VideoSink(beforeWrite: { if $0 == 0 { try gate.hold() } })
        let recorder = RecordingFrameEncoder()
        let queue = DL3AsyncTransferQueue(sink: sink, encoder: recorder, maxInFlight: 1)

        // Frame 1 blocks in-flight on the worker.
        XCTAssertTrue(queue.enqueueFrame(
            texture: texture, dirtyRects: [CGRect(x: 0, y: 0, width: 8, height: 8)], width: 64, height: 8
        ))
        try gate.waitForWrite()

        // Frame 2 becomes pending with valid damage plus CGRect.zero, NaN, and infinite rects.
        let validSuperseded = CGRect(x: 32, y: 0, width: 8, height: 8)
        let nanRect = CGRect(x: CGFloat.nan, y: 0, width: 8, height: 8)
        let infRect = CGRect(x: 0, y: 0, width: CGFloat.infinity, height: 8)
        XCTAssertTrue(queue.enqueueFrame(
            texture: texture, dirtyRects: [.zero, nanRect, infRect, .null, validSuperseded], width: 64, height: 8
        ))
        // Frame 3 supersedes Frame 2 and recovers damage.
        let newest = CGRect(x: 40, y: 0, width: 8, height: 8)
        XCTAssertTrue(queue.enqueueFrame(texture: texture, dirtyRects: [newest], width: 64, height: 8))

        gate.release()
        guard completes({ queue.drain(); queue.stop() }) else {
            return XCTFail("The queue did not drain")
        }

        let recorded = recorder.recordedDirtyRects
        XCTAssertEqual(recorded.count, 2)
        // Frame 3 should carry newest + validSuperseded without being stretched to (0, 0) or poisoned by NaN.
        XCTAssertEqual(recorded[1], [newest, validSuperseded])

        // Also verify superseding a frame with ONLY zero/NaN rects leaves skippedDamage empty.
        let gate2 = FirstWriteGate()
        defer { gate2.release() }
        let sink2 = MockDL3VideoSink(beforeWrite: { if $0 == 0 { try gate2.hold() } })
        let recorder2 = RecordingFrameEncoder()
        let queue2 = DL3AsyncTransferQueue(sink: sink2, encoder: recorder2, maxInFlight: 1)
        XCTAssertTrue(queue2.enqueueFrame(
            texture: texture, dirtyRects: [CGRect(x: 0, y: 0, width: 8, height: 8)], width: 64, height: 8
        ))
        try gate2.waitForWrite()
        XCTAssertTrue(queue2.enqueueFrame(
            texture: texture, dirtyRects: [.zero, nanRect], width: 64, height: 8
        ))
        XCTAssertTrue(queue2.enqueueFrame(texture: texture, dirtyRects: [newest], width: 64, height: 8))
        gate2.release()
        guard completes({ queue2.drain(); queue2.stop() }) else {
            return XCTFail("The second queue did not drain")
        }
        XCTAssertEqual(recorder2.recordedDirtyRects.count, 2)
        XCTAssertEqual(recorder2.recordedDirtyRects[1], [newest])
    }

    func testQueueRoutesWritesToCustomBaseChannel() throws {
        let texture = try makeTexture()
        let sink = MockDL3VideoSink()
        let queue = DL3AsyncTransferQueue(sink: sink, encoder: MockFrameEncoder(), baseChannel: 1)

        XCTAssertTrue(enqueue(tileX: 0, on: queue, texture: texture))
        guard completes({ queue.drain(); queue.stop() }) else {
            return XCTFail("The queue did not drain")
        }
        XCTAssertEqual(sink.writes.map(\.baseChannel), [1])
    }

    func testType2EncoderPreservesStateWhenEncodeThrows() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("This test requires a Metal device.")
        }
        let validDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: 512, height: 32, mipmapped: false
        )
        let smallDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: 64, height: 16, mipmapped: false
        )
        let validTexture = try XCTUnwrap(device.makeTexture(descriptor: validDesc))
        let smallTexture = try XCTUnwrap(device.makeTexture(descriptor: smallDesc))
        let encoder = try DL3Type2FrameEncoder(device: device)

        // 1. Failing on frame 1 must not mark hasSentFullFrame = true.
        XCTAssertThrowsError(try encoder.encodeDirtyFrame(
            texture: smallTexture, dirtyRects: [CGRect(x: 0, y: 0, width: 64, height: 16)], width: 512, height: 32
        ))

        // 2. Frame 1 (valid) must still encode a full 512×32 frame (16 groups of 64×16) and set needsSecondBankSeed.
        let frame1 = try encoder.encodeDirtyFrame(
            texture: validTexture, dirtyRects: [CGRect(x: 0, y: 0, width: 64, height: 16)], width: 512, height: 32
        )
        XCTAssertEqual(frame1.count, 16)

        // 3. Failing on frame 2 must not clear needsSecondBankSeed.
        XCTAssertThrowsError(try encoder.encodeDirtyFrame(
            texture: smallTexture, dirtyRects: [CGRect(x: 0, y: 0, width: 64, height: 16)], width: 512, height: 32
        ))

        // 4. Frame 2 (valid) must still seed bank 1 with a full 512×32 frame (16 groups) and record (0..256, y=0..16).
        let frame2 = try encoder.encodeDirtyFrame(
            texture: validTexture, dirtyRects: [CGRect(x: 0, y: 0, width: 64, height: 16)], width: 512, height: 32
        )
        XCTAssertEqual(frame2.count, 16)

        // 5. Failing on frame 3 with (256, 16, 64, 16) must not overwrite prevDirtyRects from frame 2.
        XCTAssertThrowsError(try encoder.encodeDirtyFrame(
            texture: smallTexture, dirtyRects: [CGRect(x: 256, y: 16, width: 64, height: 16)], width: 512, height: 32
        ))

        // 6. Frame 3 (valid) with damage at (256, 16, 64, 16) must still union with frame 2's (0..256, y=0..16):
        //    4 groups for (0..256, y=0..16) + 4 groups for (256..512, y=16..32) = 8 groups
        //    (if step 5 had overwritten prevDirtyRects with (256, 16), this would only emit 4 groups).
        let frame3 = try encoder.encodeDirtyFrame(
            texture: validTexture, dirtyRects: [CGRect(x: 256, y: 16, width: 64, height: 16)], width: 512, height: 32
        )
        XCTAssertEqual(frame3.count, 8)
    }

    func testType2EncoderCoalescedPayloadsMatchDirtyBlocksAndPreserveStateOnThrow() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("This test requires a Metal device.")
        }
        let validDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: 512, height: 32, mipmapped: false
        )
        let smallDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: 64, height: 16, mipmapped: false
        )
        let validTexture = try XCTUnwrap(device.makeTexture(descriptor: validDesc))
        let smallTexture = try XCTUnwrap(device.makeTexture(descriptor: smallDesc))

        let blockEncoder = try DL3Type2FrameEncoder(device: device)
        let slabEncoder = try DL3Type2FrameEncoder(device: device)

        // Throwing on frame 1 must not advance 2-bank state.
        XCTAssertThrowsError(try slabEncoder.encodeDirtyPacketPayloads(
            texture: smallTexture, dirtyRects: [CGRect(x: 0, y: 0, width: 64, height: 16)],
            width: 512, height: 32, maxPayloadBytes: 4064
        ))

        let sequence: [[CGRect]] = [
            [CGRect(x: 0, y: 0, width: 64, height: 16)],
            [CGRect(x: 0, y: 0, width: 64, height: 16)],
            [CGRect(x: 256, y: 16, width: 64, height: 16)]
        ]
        for rects in sequence {
            let groups = try blockEncoder.encodeDirtyFrame(
                texture: validTexture, dirtyRects: rects, width: 512, height: 32
            )
            var expectedBytes = Data()
            for group in groups {
                expectedBytes.append(DL3DataBlock(opcode: .codec4TileGroup, body: Data(group.payload.dropFirst())).encode())
            }
            let slabs = try XCTUnwrap(try slabEncoder.encodeDirtyPacketPayloads(
                texture: validTexture, dirtyRects: rects, width: 512, height: 32, maxPayloadBytes: 4064
            ))
            XCTAssertTrue(slabs.allSatisfy { $0.count <= 4064 })
            let actualBytes = slabs.reduce(into: Data()) { $0.append($1) }
            XCTAssertEqual(actualBytes, expectedBytes)
        }
    }

    func testSingleAndFourPipeStripesCoverEveryGroupOnce() {
        let groups = (0..<11).map { tileX in
            PipelineTileGroup(tileX: tileX, tileY: 0, widthTiles: 1, heightTiles: 1, payload: Data([0x40, UInt8(tileX)]))
        }
        let single = DL3MultiPipeScheduler().partition(tileGroups: groups)
        XCTAssertEqual(single.map(\.baseChannel), [0x00])
        XCTAssertEqual(single.map(\.endpointAddress), [0x08])
        XCTAssertEqual(single.first?.tileGroups, groups)

        let scheduler = DL3MultiPipeScheduler(pipeCount: 4)
        let stripes = scheduler.partition(tileGroups: groups)
        XCTAssertEqual(stripes.map(\.baseChannel), [0x00, 0x01, 0x0a, 0x0b])
        XCTAssertEqual(stripes.map(\.endpointAddress), [0x08, 0x0b, 0x0a, 0x0c])
        XCTAssertEqual(stripes.map { $0.tileGroups.map(\.tileX) }, [[0, 4, 8], [1, 5, 9], [2, 6, 10], [3, 7]])
        XCTAssertEqual(stripes.flatMap(\.tileGroups).sorted { $0.tileX < $1.tileX }, groups)
        XCTAssertEqual(scheduler.partition(tileGroups: Array(groups.prefix(2))).map(\.baseChannel), [0x00, 0x01])
        XCTAssertTrue(scheduler.partition(tileGroups: []).isEmpty)
    }

    func testDroppedFrameWithOppositeCornersDoesNotExplodeIntoFullScreenBBox() throws {
        let texture = try makeTexture()
        let gate = FirstWriteGate()
        defer { gate.release() }
        let sink = MockDL3VideoSink(beforeWrite: { if $0 == 0 { try gate.hold() } })
        let recorder = RecordingFrameEncoder()
        let queue = DL3AsyncTransferQueue(sink: sink, encoder: recorder, maxInFlight: 1)

        let topLeft = CGRect(x: 0, y: 0, width: 64, height: 16)
        let bottomRight = CGRect(x: 3376, y: 1424, width: 64, height: 16)
        let newest = CGRect(x: 512, y: 256, width: 64, height: 16)

        // Frame 1 occupies the in-flight USB stage.
        XCTAssertTrue(queue.enqueueFrame(
            texture: texture, dirtyRects: [CGRect(x: 128, y: 128, width: 64, height: 16)], width: 3440, height: 1440
        ))
        try gate.waitForWrite()

        // Frame 2 is pending with two opposite-corner dirty rects.
        XCTAssertTrue(queue.enqueueFrame(
            texture: texture, dirtyRects: [topLeft, bottomRight], width: 3440, height: 1440
        ))
        // Frame 3 supersedes Frame 2; bitset recovery must preserve ONLY the two opposite corners.
        XCTAssertTrue(queue.enqueueFrame(
            texture: texture, dirtyRects: [newest], width: 3440, height: 1440
        ))

        gate.release()
        guard completes({ queue.drain(); queue.stop() }) else {
            return XCTFail("The queue did not drain")
        }

        let recorded = recorder.recordedDirtyRects
        XCTAssertEqual(recorded.count, 2)
        let frame3Rects = recorded[1]
        XCTAssertEqual(frame3Rects.first, newest)

        let recovered = Array(frame3Rects.dropFirst())
        XCTAssertEqual(recovered.count, 2)
        XCTAssertTrue(recovered.contains(where: { $0.contains(topLeft) }))
        XCTAssertTrue(recovered.contains(where: { $0.contains(bottomRight) }))

        // Verify the screen center was NOT polluted and total recovered area is tiny (never a 3440×1440 bbox).
        let centerPoint = CGPoint(x: 1720, y: 720)
        XCTAssertFalse(recovered.contains(where: { $0.contains(centerPoint) }))
        let totalRecoveredArea = recovered.reduce(0.0) { $0 + Double($1.width * $1.height) }
        XCTAssertLessThan(totalRecoveredArea, 4_096.0)
    }

    func testAppendPresentBlocksMatchesBuildFrameBlocksAndBankFlip() {
        let reference = DL3DoubleBufferDriver(bankSize: 0x0300_0000)
        let coalesced = DL3DoubleBufferDriver(bankSize: 0x0300_0000)

        // Empty payloads must be a no-op and must not flip backBank or increment frameId.
        var emptyPayloads: [Data] = []
        coalesced.appendPresentBlocks(to: &emptyPayloads)
        XCTAssertTrue(emptyPayloads.isEmpty)

        for frameIndex in 0..<3 {
            let refBlocks = reference.buildFrameBlocks(tileGroups: [type2Group])
            var expectedTrailer = Data()
            for block in refBlocks.dropFirst() {
                expectedTrailer.append(block.encode())
            }
            XCTAssertEqual(expectedTrailer.count, 28)

            if frameIndex != 1 {
                // Case A: trailer fits inside the last slab.
                let prefix = Data([0x11, 0x22, 0x33])
                var payloads = [prefix]
                coalesced.appendPresentBlocks(to: &payloads, maxPayloadBytes: 4064)
                XCTAssertEqual(payloads.count, 1)
                XCTAssertEqual(payloads[0], prefix + expectedTrailer)
            } else {
                // Case B: last slab is too full -> trailer spills into a new slab.
                let fullSlab = Data(repeating: 0xaa, count: 4050)
                var payloads = [fullSlab]
                coalesced.appendPresentBlocks(to: &payloads, maxPayloadBytes: 4064)
                XCTAssertEqual(payloads.count, 2)
                XCTAssertEqual(payloads[0], fullSlab)
                XCTAssertEqual(payloads[1], expectedTrailer)
            }
        }
    }

    func testTwoStagePipelineOverlapsEncodeWithUSBReleasesSourceEarlyAndPreservesFIFO() throws {
        let texture = try makeTexture()
        let gate = FirstWriteGate()
        defer { gate.release() }
        let sink = MockDL3VideoSink(beforeWrite: { if $0 == 0 { try gate.hold() } })

        let encode2Done = DispatchSemaphore(value: 0)
        let encoder = CallbackFrameEncoder { callIndex, dirtyRects in
            let tileX = Int(dirtyRects[0].minX) / 8
            if callIndex == 1 {
                encode2Done.signal()
            }
            return [PipelineTileGroup(
                tileX: tileX, tileY: 0, widthTiles: 1, heightTiles: 1,
                payload: Data([0x40, UInt8(tileX), 1])
            )]
        }
        let queue = DL3AsyncTransferQueue(sink: sink, encoder: encoder, maxInFlight: 2)

        final class FrameSourceToken {}
        weak var weakSource1: FrameSourceToken?
        weak var weakSource2: FrameSourceToken?

        autoreleasepool {
            let source1 = FrameSourceToken()
            weakSource1 = source1
            XCTAssertTrue(queue.enqueueFrame(
                texture: texture, dirtyRects: [CGRect(x: 8, y: 0, width: 8, height: 8)],
                width: 64, height: 8, retaining: source1
            ))
        }
        // Wait until Frame 1 is blocked inside Stage 2 (USB).
        try gate.waitForWrite()

        // Frame 1's source must be released before Stage 2 finishes!
        XCTAssertTrue(waitUntil(timeout: 2.0) { weakSource1 == nil }, "Frame 1 source was retained during USB write")

        // Enqueue Frame 2 while Frame 1 is STILL blocked inside Stage 2 (USB).
        autoreleasepool {
            let source2 = FrameSourceToken()
            weakSource2 = source2
            XCTAssertTrue(queue.enqueueFrame(
                texture: texture, dirtyRects: [CGRect(x: 16, y: 0, width: 8, height: 8)],
                width: 64, height: 8, retaining: source2
            ))
        }
        // Stage 1 must overlap and finish encoding Frame 2 while Frame 1 is still blocked in USB!
        XCTAssertEqual(encode2Done.wait(timeout: .now() + .seconds(2)), .success, "Stage 1 did not overlap with slow USB")
        // Frame 2's source must also be released immediately after Stage 1, BEFORE Frame 1 finishes USB!
        XCTAssertTrue(waitUntil(timeout: 2.0) { weakSource2 == nil }, "Frame 2 source was not released after Stage 1")
        XCTAssertEqual(sink.writes.count, 1, "Frame 2 must wait for Frame 1 on USB")

        // Enqueue Frame 3 while Frame 1 is still in USB (becomes pending).
        XCTAssertTrue(queue.enqueueFrame(
            texture: texture, dirtyRects: [CGRect(x: 24, y: 0, width: 8, height: 8)], width: 64, height: 8
        ))

        gate.release()
        guard completes({ queue.drain(); queue.stop() }) else {
            return XCTFail("The 2-stage queue did not drain")
        }

        // Strict FIFO presentation order: Frame 1 -> Frame 2 -> Frame 3, banks 0 -> 1 -> 0, frameIds 1 -> 2 -> 3.
        let writes = sink.writes
        XCTAssertEqual(writes.count, 3)
        XCTAssertEqual(
            writes.map { write in write.blocks.filter { $0.opcode == .storeBlock }.map { Array($0.body.dropFirst(7).prefix(2)) } },
            [[[0x40, 1]], [[0x40, 2]], [[0x40, 3]]]
        )
        XCTAssertEqual(
            writes.map { $0.blocks.first(where: { $0.opcode == .presentFrame })?.body.first },
            [0, 1, 0]
        )
        XCTAssertEqual(
            writes.map { $0.blocks.last?.body },
            [Data([0, 1, 0]), Data([0, 2, 0]), Data([0, 3, 0])]
        )
    }

    func testQueueUsesZeroCopyCoalescedPayloadsWhenSupportedBySinkAndEncoder() throws {
        let texture = try makeTexture()
        let sink = CoalescedMockDL3VideoSink()
        let encoder = CoalescedMockFrameEncoder()
        let queue = DL3AsyncTransferQueue(sink: sink, encoder: encoder, maxInFlight: 2)

        XCTAssertTrue(queue.enqueueFrame(
            texture: texture, dirtyRects: [CGRect(x: 0, y: 0, width: 64, height: 16)], width: 64, height: 16
        ))
        XCTAssertTrue(queue.enqueueFrame(
            texture: texture, dirtyRects: [CGRect(x: 0, y: 0, width: 64, height: 16)], width: 64, height: 16
        ))
        guard completes({ queue.drain(); queue.stop() }) else {
            return XCTFail("The coalesced queue did not drain")
        }

        XCTAssertEqual(sink.routedBlockWrites, 0)
        XCTAssertEqual(sink.coalescedWrites.count, 2)
        // Each slab starts with our 4-byte fake Type-2 block followed by the 28-byte present/blit/sync trailer.
        XCTAssertEqual(sink.coalescedWrites[0].first?.count, 32)
        XCTAssertEqual(sink.coalescedWrites[1].first?.count, 32)
        // Verify alternating presentFrame bank flag byte (offset 4 + 3 = 7).
        XCTAssertEqual(sink.coalescedWrites[0].first?[7], 0)
        XCTAssertEqual(sink.coalescedWrites[1].first?[7], 1)
        XCTAssertEqual(queue.metrics.framesSent, 2)
        XCTAssertEqual(queue.metrics.bytesSent, 64)
    }

    private var type2Group: PipelineTileGroup {
        PipelineTileGroup(tileX: 0, tileY: 0, widthTiles: 0, heightTiles: 0, payload: Data([0x40, 0x11, 0x22]))
    }

    private var timing: DL3VideoModeTiming {
        DL3VideoModeTiming(
            headId: 1, hActive: 3440, hBlank: 160, hSyncEndOffset: 48, hSyncWidth: 32,
            vActive: 1440, vBlank: 41, vSyncEndOffset: 3, vSyncWidth: 10, flags: 0x0200,
            pixelClockHz: 546_000_000, refreshRateHz: 100, ifbStridePixels: 3456, ifbHeightLines: 1440, modeFlags32: 0x3e
        )
    }

    private func makeTexture() throws -> MTLTexture {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("The queue fixture needs a Metal texture") }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 64, height: 8, mipmapped: false)
        return try XCTUnwrap(device.makeTexture(descriptor: descriptor))
    }

    private func enqueue(tileX: Int, on queue: DL3AsyncTransferQueue, texture: MTLTexture) -> Bool {
        queue.enqueueFrame(texture: texture, dirtyRects: [CGRect(x: CGFloat(tileX * 8), y: 0, width: 8, height: 8)], width: 64, height: 8)
    }

    private func completes(_ operation: @escaping @Sendable () -> Void) -> Bool {
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            operation()
            finished.signal()
        }
        return finished.wait(timeout: .now() + .seconds(5)) == .success
    }

    private func waitUntil(timeout: TimeInterval, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            usleep(2_000)
        }
        return condition()
    }
}

private final class MockDL3VideoSink: DL3VideoSink {
    struct VideoWrite: Equatable {
        let baseChannel: UInt8
        let blocks: [DL3DataBlock]
    }

    enum Event: Equatable {
        case rpc(DL3RPCMessage)
        case open(channelId: UInt8, sessionSeq: UInt8, epoch: UInt8)
        case write(VideoWrite)
    }

    private let lock = NSLock()
    private var log: [Event] = []
    private var nextSequence: UInt16 = 0
    private var writeCount = 0
    private let query30Payload: Data
    private let rejectedOpcode: UInt16?
    private let beforeWrite: ((Int) throws -> Void)?

    init(
        query30Payload: Data = Data([0x25, 0x04, 0xfe, 0x17, 0x02, 0x06, 0x18, 0x08, 0x01]),
        rejectedOpcode: UInt16? = nil,
        beforeWrite: ((Int) throws -> Void)? = nil
    ) {
        self.query30Payload = query30Payload
        self.rejectedOpcode = rejectedOpcode
        self.beforeWrite = beforeWrite
    }

    var events: [Event] { lock.withLock { log } }
    var writes: [VideoWrite] {
        events.compactMap { event in
            if case let .write(write) = event { return write }
            return nil
        }
    }

    func sendControlRPC(_ builder: (UInt16) -> DL3RPCMessage, timeoutMs: UInt32) throws -> DL3USBTransport.RPCExchangeResult {
        let request = lock.withLock {
            let request = builder(nextSequence)
            nextSequence &+= 1
            log.append(.rpc(request))
            return request
        }
        var headerExtra = Data(count: 16)
        if request.opcode == rejectedOpcode { headerExtra[14] = 0x06 }
        let reply = DL3RPCMessage(
            opcode: request.opcode, sequence: request.sequence, headerExtra: headerExtra,
            payload: request.opcode == 0x30 ? query30Payload : Data()
        )
        return .init(request: request, rawReplyPacket: .rpcDataOut(payload: reply.encode(), sessionByte: 1), rpcReply: reply)
    }

    func openVideoChannel(channelId: UInt8, sessionSeq: UInt8, epoch: UInt8) throws {
        lock.withLock { log.append(.open(channelId: channelId, sessionSeq: sessionSeq, epoch: epoch)) }
    }

    func sendRoutedVideoBlocks(_ blocks: [DL3DataBlock], baseChannel: UInt8, timeoutMs: UInt32) throws -> Int {
        let index = lock.withLock {
            let index = writeCount
            writeCount += 1
            log.append(.write(VideoWrite(baseChannel: baseChannel, blocks: blocks)))
            return index
        }
        try beforeWrite?(index)
        return blocks.reduce(0) { $0 + 16 + ((3 + $1.body.count + 15) & ~15) }
    }
}

private final class MockFrameEncoder: DL3FrameEncoderProtocol {
    func buildInitBlocks(width: UInt16, height: UInt16, strideBytes: UInt16) -> [DL3DataBlock] {
        let initBlocks: [DL3DataBlock] = [
            .decoderInit(), .streamConfig(width: width, height: height, strideBytes: strideBytes),
            .tileConfig(), .quantTable(tableId: 0)
        ]
        return initBlocks + (UInt8(6)...UInt8(10)).map { .huffmanPackedTable(tableId: $0, lengthCounts: [2]) }
    }

    func encodeDirtyFrame(texture: MTLTexture, dirtyRects: [CGRect], width: Int, height: Int) throws -> [PipelineTileGroup] {
        dirtyRects.map { rect in
            let tileX = Int(rect.minX) / 8
            let widthTiles = Int(rect.width) / 8
            return PipelineTileGroup(
                tileX: tileX, tileY: Int(rect.minY) / 8, widthTiles: widthTiles, heightTiles: Int(rect.height) / 8,
                payload: Data([0x40, UInt8(tileX), UInt8(widthTiles)])
            )
        }
    }
}

private final class RecordingFrameEncoder: DL3FrameEncoderProtocol {
    private let lock = NSLock()
    private var history: [[CGRect]] = []

    var recordedDirtyRects: [[CGRect]] { lock.withLock { history } }

    func buildInitBlocks(width: UInt16, height: UInt16, strideBytes: UInt16) -> [DL3DataBlock] {
        MockFrameEncoder().buildInitBlocks(width: width, height: height, strideBytes: strideBytes)
    }

    func encodeDirtyFrame(texture: MTLTexture, dirtyRects: [CGRect], width: Int, height: Int) throws -> [PipelineTileGroup] {
        lock.withLock { history.append(dirtyRects) }
        return [PipelineTileGroup(tileX: 0, tileY: 0, widthTiles: 1, heightTiles: 1, payload: Data([0x40, 0, 1]))]
    }
}

private enum MockTransferError: Error, Equatable {
    case timedOut
    case disconnected
}

private final class FirstWriteGate {
    private let writeStarted = DispatchSemaphore(value: 0)
    private let canFinish = DispatchSemaphore(value: 0)

    func waitForWrite() throws {
        guard writeStarted.wait(timeout: .now() + .seconds(5)) == .success else { throw MockTransferError.timedOut }
    }

    func hold() throws {
        writeStarted.signal()
        guard canFinish.wait(timeout: .now() + .seconds(5)) == .success else { throw MockTransferError.timedOut }
    }

    func release() { canFinish.signal() }
}

private final class CallbackFrameEncoder: DL3FrameEncoderProtocol {
    private let lock = NSLock()
    private var callCount = 0
    private let onEncode: (Int, [CGRect]) throws -> [PipelineTileGroup]

    init(_ onEncode: @escaping (Int, [CGRect]) throws -> [PipelineTileGroup]) {
        self.onEncode = onEncode
    }

    func buildInitBlocks(width: UInt16, height: UInt16, strideBytes: UInt16) -> [DL3DataBlock] {
        MockFrameEncoder().buildInitBlocks(width: width, height: height, strideBytes: strideBytes)
    }

    func encodeDirtyFrame(texture: MTLTexture, dirtyRects: [CGRect], width: Int, height: Int) throws -> [PipelineTileGroup] {
        let index = lock.withLock {
            let current = callCount
            callCount += 1
            return current
        }
        return try onEncode(index, dirtyRects)
    }
}

private final class CoalescedMockDL3VideoSink: DL3VideoSink {
    var supportsCoalescedPayloads: Bool { true }
    private let lock = NSLock()
    private var _coalescedWrites: [[Data]] = []
    private var _routedBlockWrites = 0

    var coalescedWrites: [[Data]] { lock.withLock { _coalescedWrites } }
    var routedBlockWrites: Int { lock.withLock { _routedBlockWrites } }

    func sendControlRPC(_ builder: (UInt16) -> DL3RPCMessage, timeoutMs: UInt32) throws -> DL3USBTransport.RPCExchangeResult {
        throw MockTransferError.disconnected
    }

    func openVideoChannel(channelId: UInt8, sessionSeq: UInt8, epoch: UInt8) throws {}

    func sendRoutedVideoBlocks(_ blocks: [DL3DataBlock], baseChannel: UInt8, timeoutMs: UInt32) throws -> Int {
        lock.withLock { _routedBlockWrites += 1 }
        return 0
    }

    func sendCoalescedVideoPayloads(_ payloads: [Data], baseChannel: UInt8, timeoutMs: UInt32) throws -> Int {
        lock.withLock { _coalescedWrites.append(payloads) }
        return payloads.reduce(0) { $0 + $1.count }
    }
}

private final class CoalescedMockFrameEncoder: DL3FrameEncoderProtocol {
    func buildInitBlocks(width: UInt16, height: UInt16, strideBytes: UInt16) -> [DL3DataBlock] {
        MockFrameEncoder().buildInitBlocks(width: width, height: height, strideBytes: strideBytes)
    }

    func encodeDirtyFrame(texture: MTLTexture, dirtyRects: [CGRect], width: Int, height: Int) throws -> [PipelineTileGroup] {
        XCTFail("Expected coalesced payload path to be used instead of encodeDirtyFrame")
        return []
    }

    func encodeDirtyPacketPayloads(
        texture: MTLTexture, dirtyRects: [CGRect], width: Int, height: Int, maxPayloadBytes: Int
    ) throws -> [Data]? {
        [Data([0x02, 0x00, 0x40, 0x99])]
    }
}
