import CoreGraphics
import Dispatch
import Foundation
import Metal

public protocol DL3VideoSink: AnyObject {
    var supportsCoalescedPayloads: Bool { get }
    func sendControlRPC(
        _ builder: (UInt16) -> DL3RPCMessage,
        timeoutMs: UInt32
    ) throws -> DL3USBTransport.RPCExchangeResult
    func openVideoChannel(channelId: UInt8, sessionSeq: UInt8, epoch: UInt8) throws
    func sendRoutedVideoBlocks(_ blocks: [DL3DataBlock], baseChannel: UInt8, timeoutMs: UInt32) throws -> Int
    func sendCoalescedVideoPayloads(_ payloads: [Data], baseChannel: UInt8, timeoutMs: UInt32) throws -> Int
}

public extension DL3VideoSink {
    var supportsCoalescedPayloads: Bool { false }

    func sendCoalescedVideoPayloads(_ payloads: [Data], baseChannel: UInt8, timeoutMs: UInt32) throws -> Int {
        0
    }
}

extension DL3USBTransport: DL3VideoSink {
    public var supportsCoalescedPayloads: Bool { true }

    public func openVideoChannel(channelId: UInt8, sessionSeq: UInt8, epoch: UInt8) throws {
        try openVideoChannel(
            channelId: channelId,
            sessionSeq: sessionSeq,
            epoch: epoch,
            sessionFlags: (channelId & 0x10) != 0 ? 0x0010 : 0x0000
        )
    }

    public func sendControlRPC(
        _ builder: (UInt16) -> DL3RPCMessage,
        timeoutMs: UInt32
    ) throws -> RPCExchangeResult {
        try sendRPC(builder, timeoutMs: timeoutMs)
    }
}

/// An encoded Codec 4 group. Geometry is in 8×8 tile units.
public struct PipelineTileGroup: Equatable {
    public let tileX: Int
    public let tileY: Int
    public let widthTiles: Int
    public let heightTiles: Int
    public let payload: Data

    public init(tileX: Int, tileY: Int, widthTiles: Int, heightTiles: Int, payload: Data) {
        self.tileX = tileX
        self.tileY = tileY
        self.widthTiles = widthTiles
        self.heightTiles = heightTiles
        self.payload = payload
    }
}

public protocol DL3FrameEncoderProtocol: AnyObject {
    /// Decoder init, stream config, tile config, quant table, and five packed Huffman tables, in that order.
    func buildInitBlocks(width: UInt16, height: UInt16, strideBytes: UInt16) -> [DL3DataBlock]

    /// Dirt is in source pixel coordinates, relative to the preceding capture.
    func encodeDirtyFrame(texture: MTLTexture, dirtyRects: [CGRect], width: Int, height: Int) throws -> [PipelineTileGroup]

    /// Optional zero-copy path returning pre-coalesced encoded `DL3DataBlock` slabs (`<= maxPayloadBytes` each).
    /// Return `nil` to fall back to `encodeDirtyFrame`.
    func encodeDirtyPacketPayloads(
        texture: MTLTexture,
        dirtyRects: [CGRect],
        width: Int,
        height: Int,
        maxPayloadBytes: Int
    ) throws -> [Data]?

    /// Discards stream history. The owner serializes this with frame encoding.
    func reset()
}

public extension DL3FrameEncoderProtocol {
    func encodeDirtyPacketPayloads(
        texture: MTLTexture,
        dirtyRects: [CGRect],
        width: Int,
        height: Int,
        maxPayloadBytes: Int
    ) throws -> [Data]? {
        nil
    }

    func reset() {}
}

/// Ring allocator for IFB StoreBlocks, outside both framebuffer banks.
public struct DL3IFBHeapAllocator {
    private let minimumBaseOffset: UInt32
    private var baseOffset: UInt32
    private let capacityBytes: UInt32
    private var nextOffset: UInt32 = 0

    public init(baseOffset: UInt32 = 0x0400_0000, capacityBytes: UInt32 = 0x0100_0000) {
        let alignedBase = (UInt64(baseOffset) + 3) & ~3
        let end = UInt64(baseOffset) + UInt64(capacityBytes)
        precondition(end <= UInt64(UInt32.max) + 1 && end >= alignedBase + 4, "Invalid IFB scratch heap range")
        let base = UInt32(alignedBase)
        self.minimumBaseOffset = base
        self.baseOffset = base
        self.capacityBytes = UInt32((end - alignedBase) & ~3)
    }

    /// Reserves aligned space without straddling the end of the heap.
    /// Byte counts must fit within the usable heap; zero returns the next address without reserving space.
    public mutating func allocate(byteCount: Int) -> UInt32 {
        precondition(byteCount >= 0 && byteCount <= Int(capacityBytes), "IFB allocation exceeds scratch heap")
        let size = UInt32((byteCount + 3) & ~3)
        if size > capacityBytes - nextOffset {
            nextOffset = 0
        }
        let address = baseOffset + nextOffset
        nextOffset += size
        if nextOffset == capacityBytes {
            nextOffset = 0
        }
        return address
    }

    fileprivate mutating func reset() {
        nextOffset = 0
    }

    fileprivate mutating func reserveFramebufferBanks(bankSize: UInt32) {
        let framebufferEnd = (UInt64(bankSize) * 2 + 3) & ~3
        let base = max(UInt64(minimumBaseOffset), framebufferEnd)
        precondition(base + UInt64(capacityBytes) <= UInt64(UInt32.max) + 1, "IFB scratch heap must fit after both framebuffer banks")
        baseOffset = UInt32(base)
    }
}

public enum DL3DisplayPipelineError: Error, LocalizedError, Equatable {
    case missingRPCReply(opcode: UInt16)
    case rpcRejected(opcode: UInt16, status: UInt16)
    case shortQuery30Reply(byteCount: Int)
    case unsupportedCursorFormat(UInt8)

    public var errorDescription: String? {
        switch self {
        case let .missingRPCReply(opcode):
            return String(format: "Missing reply for DL3 RPC 0x%02x", opcode)
        case let .rpcRejected(opcode, status):
            return String(format: "DL3 RPC 0x%02x failed with status 0x%04x", opcode, status)
        case let .shortQuery30Reply(byteCount):
            return "DL3 head resource reply is too short: got \(byteCount) bytes, need at least 9"
        case let .unsupportedCursorFormat(format):
            return "Unsupported DL3 cursor format \(format)"
        }
    }
}

/// Framebuffer and IFB state for one video stream. Serialize bring-up, frame construction,
/// and frame writes for that stream (the transfer queue serializes frame work).
public final class DL3DoubleBufferDriver {
    public private(set) var bankSizeBytes: UInt32
    private var heap: DL3IFBHeapAllocator
    private var backBank: UInt8 = 0
    private var nextFrameId: UInt16 = 1

    public init(heap: DL3IFBHeapAllocator = .init(), bankSize: UInt32 = 0x0200_0000) {
        self.bankSizeBytes = bankSize
        self.heap = heap
        self.heap.reserveFramebufferBanks(bankSize: bankSize)
    }

    public static func bankSize(strideBytes: UInt16, heightLines: UInt16) -> UInt32 {
        let bytes = UInt64(strideBytes) * UInt64(heightLines)
        let alignment: UInt64 = 0x0100_0000
        let aligned = (bytes + alignment - 1) & ~(alignment - 1)
        return UInt32(clamping: max(0x0200_0000, aligned))
    }

    /// Sets the bank spacing and scratch heap location before stream initialization.
    public func configureBanks(strideBytes: UInt16, heightLines: UInt16) {
        bankSizeBytes = Self.bankSize(strideBytes: strideBytes, heightLines: heightLines)
        heap.reserveFramebufferBanks(bankSize: bankSizeBytes)
    }

    public func reset() {
        heap.reset()
        backBank = 0
        nextFrameId = 1
    }

    /// The sink must already have opened control sessions 0 and 1.
    public func bringUpDisplay(
        sink: DL3VideoSink,
        outputId: UInt8,
        headId: UInt8,
        timing: DL3VideoModeTiming,
        encoder: DL3FrameEncoderProtocol
    ) throws {
        let resources = try sendControl(sink) { DL3RPCMessage.queryHeadResources(seq: $0) }
        guard let allocation = DL3RPCMessage.headResourceAllocation(
            fromQuery30Payload: resources.payload, headId: headId, shared: true
        ) else {
            throw DL3DisplayPipelineError.shortQuery30Reply(byteCount: resources.payload.count)
        }
        try sendControl(sink) {
            DL3RPCMessage.setHeadResources(
                headId: headId, resourceParam: allocation.resourceParam, start: allocation.start,
                count: allocation.count, seq: $0
            )
        }
        try sendControl(sink) { DL3RPCMessage.setDeviceEnable(true, seq: $0) }
        // DL-6950 returns 0x000a ("already in state") on SetOutputPower (0x40) when output is already D0.
        try sendControl(sink, acceptedStatuses: [0x0000, 0x000a]) {
            DL3RPCMessage.setOutputPower(outputId: outputId, enabled: true, seq: $0)
        }
        try sendControl(sink) { DL3RPCMessage.setOutputHotplug(outputId: outputId, enabled: true, seq: $0) }
        try sendControl(sink) { DL3RPCMessage.setOutputEnable4c(outputId: outputId, enabled: true, seq: $0) }
        try sendControl(sink) { DL3RPCMessage.setOutputEnable4b(outputId: outputId, enabled: true, seq: $0) }
        try sendControl(sink) { DL3RPCMessage.bindOutputToHead(outputId: outputId, headId: headId, seq: $0) }

        var mode = timing
        mode.headId = headId
        mode.pixelFormat = DL3VideoModeTiming.dl6950SetModePixelFormat
        mode.ifbStridePixels = DL3VideoModeTiming.dl6950FixedStrideBytes
        mode.ifbHeightLines = DL3VideoModeTiming.dl6950HeightLines
        mode.colorSpace = DL3VideoModeTiming.dl6950BitsPerChannel
        if (mode.flags & 0x0400) == 0 {
            mode.flags |= 0x0400
        }
        try sendControl(sink) { DL3RPCMessage.setMode(mode, seq: $0) }
        // Unread Vsync events on EP 0x84 can starve keepalive replies.
        try sendControl(sink) { DL3RPCMessage.setVsyncEvents(headId: headId, enabled: false, seq: $0) }
        try sendControl(sink) { DL3RPCMessage.setPowerState(headId: headId, state: 0, seq: $0) }
        try sendControl(sink) { DL3RPCMessage.setBlanking(headId: headId, enabled: false, seq: $0) }

        // Open video channel 0x00 with initial session epoch 1:
        try sink.openVideoChannel(channelId: 0x00, sessionSeq: 2, epoch: 1)
        configureBanks(strideBytes: mode.ifbStridePixels, heightLines: mode.vActive)
        reset()
        encoder.reset()
        var blocks = encoder.buildInitBlocks(width: mode.hActive, height: mode.vActive, strideBytes: mode.ifbStridePixels)
        blocks.append(.blitTileGroup(flags: 0, ifbAddress: 0, tileParam: bankSizeBytes))
        _ = try sink.sendRoutedVideoBlocks(blocks, baseChannel: 0, timeoutMs: 1_000)
    }

    private static func isValidRawRectGroup(_ group: PipelineTileGroup) -> Bool {
        guard group.payload.first == DL3VideoBlockOpcode.rawRect.rawValue,
              group.payload.count > 1,
              group.widthTiles > 0, group.heightTiles > 0 else {
            return false
        }
        let (pixels, overflow1) = group.widthTiles.multipliedReportingOverflow(by: group.heightTiles)
        guard !overflow1 else { return false }
        let (pixelBytes, overflow2) = pixels.multipliedReportingOverflow(by: 4)
        guard !overflow2 else { return false }
        let (expected, overflow3) = pixelBytes.addingReportingOverflow(1)
        guard !overflow3 else { return false }
        return group.payload.count == expected
    }

    /// Builds and advances one nonempty frame. Write the resulting blocks in order before building another frame.
    public func buildFrameBlocks(tileGroups: [PipelineTileGroup]) -> [DL3DataBlock] {
        guard let first = tileGroups.first else { return [] }
        var blocks: [DL3DataBlock] = []

        // RawRect (`0x03`) tags carry exact pixel dimensions.
        if Self.isValidRawRectGroup(first) {
            blocks.reserveCapacity(tileGroups.count + 3)
            for strip in tileGroups {
                guard Self.isValidRawRectGroup(strip) else { continue }
                let pixels = Data(strip.payload.dropFirst())
                blocks.append(.rawRect(
                    posX: UInt16(clamping: strip.tileX),
                    posY: UInt16(clamping: strip.tileY),
                    width: UInt16(clamping: strip.widthTiles),
                    height: UInt16(clamping: strip.heightTiles),
                    pixelFormat: 0x01,
                    pixels: pixels
                ))
            }
        } else if first.payload.first == DL3VideoBlockOpcode.codec4TileGroup.rawValue,
                  first.widthTiles == 0, first.heightTiles == 0, first.payload.count > 1 {
            // Type-2 (`0x0304`) tags carry the inline `0x40` body with explicit pixel coordinates.
            blocks.reserveCapacity(tileGroups.count + 3)
            for group in tileGroups {
                guard group.payload.first == DL3VideoBlockOpcode.codec4TileGroup.rawValue,
                      group.payload.count > 1 else { continue }
                blocks.append(DL3DataBlock(
                    opcode: .codec4TileGroup,
                    body: Data(group.payload.dropFirst())
                ))
            }
        } else {
            blocks.reserveCapacity(2 * tileGroups.count + 3)
            for group in tileGroups {
                // StoreBlock's 4-byte aligned region starts at the two-byte stored length.
                let address = heap.allocate(byteCount: group.payload.count + 2)
                let tileParam = UInt32(group.tileX & 0xffff) | (UInt32(group.tileY & 0xffff) << 16)
                blocks.append(.storeBlock(ifbAddress: address, payload: group.payload))
                blocks.append(.blitTileGroup(flags: 0x01, ifbAddress: address, tileParam: tileParam))
            }
        }

        let presented = UInt32(backBank) * bankSizeBytes
        let frameId = nextFrameId
        blocks.append(.presentFrame(ifbAddress: presented, flags: backBank, param: 0, frameSeq: UInt8(truncatingIfNeeded: frameId)))
        backBank ^= 1
        blocks.append(.blitTileGroup(flags: backBank, ifbAddress: UInt32(backBank) * bankSizeBytes, tileParam: presented))
        blocks.append(.frameSync(frameId: frameId))
        nextFrameId &+= 1
        return blocks
    }

    /// Appends the 3 end-of-frame blocks (`presentFrame`, `blitTileGroup`, `frameSync`) directly
    /// to pre-coalesced Type-2 payload slabs and flips `backBank`, without allocating `[DL3DataBlock]`.
    public func appendPresentBlocks(to payloads: inout [Data], maxPayloadBytes: Int = 4064) {
        guard !payloads.isEmpty else { return }
        let presented = UInt32(backBank) * bankSizeBytes
        let presentFlags = backBank
        let frameId = nextFrameId
        backBank ^= 1
        let nextBank = backBank
        let nextBankAddr = UInt32(nextBank) * bankSizeBytes
        nextFrameId &+= 1

        // 10B presentFrame (0x05) + 12B blitTileGroup (0x04) + 6B frameSync (0x0c) = 28 bytes.
        var tail: (
            UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
            UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
            UInt8, UInt8, UInt8, UInt8, UInt8, UInt8
        ) = (
            // presentFrame: length=8 (0x0008), opcode=0x05, flags, presented(LE32), param=0, frameSeq
            0x08, 0x00, DL3VideoBlockOpcode.presentFrame.rawValue,
            presentFlags,
            UInt8(presented & 0xff), UInt8((presented >> 8) & 0xff),
            UInt8((presented >> 16) & 0xff), UInt8((presented >> 24) & 0xff),
            0x00, UInt8(truncatingIfNeeded: frameId),
            // blitTileGroup: length=10 (0x000a), opcode=0x04, flags=nextBank, ifbAddress=nextBankAddr, tileParam=presented
            0x0a, 0x00, DL3VideoBlockOpcode.blitTileGroup.rawValue,
            nextBank,
            UInt8(nextBankAddr & 0xff), UInt8((nextBankAddr >> 8) & 0xff),
            UInt8((nextBankAddr >> 16) & 0xff), UInt8((nextBankAddr >> 24) & 0xff),
            UInt8(presented & 0xff), UInt8((presented >> 8) & 0xff),
            UInt8((presented >> 16) & 0xff), UInt8((presented >> 24) & 0xff),
            // frameSync: length=4 (0x0004), opcode=0x0c, 0x00, frameId(LE16)
            0x04, 0x00, DL3VideoBlockOpcode.frameSync.rawValue,
            0x00, UInt8(frameId & 0xff), UInt8((frameId >> 8) & 0xff)
        )

        withUnsafeBytes(of: &tail) { raw in
            if let lastIndex = payloads.indices.last,
               payloads[lastIndex].count + raw.count <= maxPayloadBytes {
                payloads[lastIndex].append(contentsOf: raw)
            } else {
                payloads.append(Data(raw))
            }
        }
    }

    /// Cursor configuration RPC: a head mask, a reserved byte, two 16-bit dimensions and a format byte.
    public func setCursorConfig(sink: DL3VideoSink, headId: UInt8, width: UInt16, height: UInt16, format: UInt8) throws {
        guard format <= 2 else { throw DL3DisplayPipelineError.unsupportedCursorFormat(format) }
        try sendControl(sink, timeoutMs: 5_000) {
            DL3RPCMessage.setCursorConfig(headId: headId, width: width, height: height, format: format, seq: $0)
        }
    }

    /// Cursor position RPC: a head mask, visibility and two signed 16-bit coordinates.
    public func updateCursorPosition(sink: DL3VideoSink, headId: UInt8, x: Int16, y: Int16, visible: Bool) throws {
        try sendControl(sink, timeoutMs: 200) {
            DL3RPCMessage.setCursorPosition(headId: headId, x: x, y: y, visible: visible, seq: $0)
        }
    }

    @discardableResult
    private func sendControl(
        _ sink: DL3VideoSink,
        timeoutMs: UInt32 = 1_500,
        acceptedStatuses: Set<UInt16> = [0x0000],
        _ builder: (UInt16) -> DL3RPCMessage
    ) throws -> DL3RPCMessage {
        let result = try sink.sendControlRPC(builder, timeoutMs: timeoutMs)
        let opcode = result.request.opcode
        guard let reply = result.rpcReply, reply.opcode == opcode else {
            throw DL3DisplayPipelineError.missingRPCReply(opcode: opcode)
        }
        guard acceptedStatuses.contains(reply.replyStatus) else {
            throw DL3DisplayPipelineError.rpcRejected(opcode: opcode, status: reply.replyStatus)
        }
        return reply
    }
}

public struct PipelineMetrics: Equatable, Sendable {
    public fileprivate(set) var framesSubmitted = 0
    public fileprivate(set) var framesSent = 0
    public fileprivate(set) var framesDropped = 0
    public fileprivate(set) var bytesSent = 0
    public fileprivate(set) var lastEncodeMs = 0.0
    public fileprivate(set) var lastUSBMs = 0.0
    /// Successful frames per second from the first submission to the most recent completed write.
    public fileprivate(set) var effectiveFPS = 0.0
}

/// Fixed-cell bitset tracking skipped damage without exploding opposite-corner updates into a full-screen bbox.
/// Uses `64×16` cells (matching Type-2 Codec 4 groups; 608 bytes for 3440×1440) on display-sized frames,
/// and `8×8` tile cells on tiny fixtures (`<= 128×32`) so sub-group tile tests stay exact.
internal struct DirtyGroupGrid {
    let frameWidth: Int
    let frameHeight: Int
    let cellWidth: Int
    let cellHeight: Int
    let cols: Int
    let rows: Int
    private var words: [UInt64]
    private(set) var isEmpty = true

    init(frameWidth: Int, frameHeight: Int, cellWidth: Int? = nil, cellHeight: Int? = nil) {
        self.frameWidth = max(0, frameWidth)
        self.frameHeight = max(0, frameHeight)
        let smallFixture = frameWidth <= 128 && frameHeight <= 32
        let cw = cellWidth ?? (smallFixture ? 8 : 64)
        let ch = cellHeight ?? (smallFixture ? 8 : 16)
        self.cellWidth = cw
        self.cellHeight = ch
        self.cols = self.frameWidth > 0 ? (self.frameWidth + cw - 1) / cw : 0
        self.rows = self.frameHeight > 0 ? (self.frameHeight + ch - 1) / ch : 0
        let totalBits = self.cols * self.rows
        self.words = Array(repeating: 0, count: (totalBits + 63) / 64)
    }

    mutating func insert(_ rect: CGRect) {
        guard cols > 0, rows > 0,
              !rect.isNull, !rect.isEmpty,
              rect.minX.isFinite, rect.minY.isFinite,
              rect.width.isFinite, rect.height.isFinite,
              rect.maxX.isFinite, rect.maxY.isFinite else {
            return
        }
        let left = max(0.0, Double(rect.minX))
        let top = max(0.0, Double(rect.minY))
        let right = min(Double(frameWidth), Double(rect.maxX))
        let bottom = min(Double(frameHeight), Double(rect.maxY))
        guard left < right, top < bottom else { return }

        let c0 = max(0, Int(floor(left)) / cellWidth)
        let c1 = min(cols, (Int(ceil(right)) + cellWidth - 1) / cellWidth)
        let r0 = max(0, Int(floor(top)) / cellHeight)
        let r1 = min(rows, (Int(ceil(bottom)) + cellHeight - 1) / cellHeight)
        guard c0 < c1, r0 < r1 else { return }

        isEmpty = false
        for r in r0..<r1 {
            let rowBase = r * cols
            for c in c0..<c1 {
                let bit = rowBase + c
                words[bit >> 6] |= (UInt64(1) << (bit & 63))
            }
        }
    }

    mutating func formUnion(_ other: DirtyGroupGrid) {
        guard !other.isEmpty else { return }
        guard words.count == other.words.count, cols == other.cols, rows == other.rows else { return }
        isEmpty = false
        for i in words.indices {
            words[i] |= other.words[i]
        }
    }

    /// Converts set bit runs into coalesced horizontal strip rectangles clipped to frame bounds.
    func coalescedRects() -> [CGRect] {
        guard !isEmpty else { return [] }
        var result: [CGRect] = []
        for r in 0..<rows {
            let rowBase = r * cols
            var c = 0
            while c < cols {
                let bit = rowBase + c
                if (words[bit >> 6] & (UInt64(1) << (bit & 63))) == 0 {
                    c += 1
                    continue
                }
                let startC = c
                c += 1
                while c < cols {
                    let nextBit = rowBase + c
                    if (words[nextBit >> 6] & (UInt64(1) << (nextBit & 63))) == 0 {
                        break
                    }
                    c += 1
                }
                let x0 = startC * cellWidth
                let x1 = min(frameWidth, c * cellWidth)
                let y0 = r * cellHeight
                let y1 = min(frameHeight, (r + 1) * cellHeight)
                if x1 > x0 && y1 > y0 {
                    result.append(CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0))
                }
            }
        }
        return result
    }
}

/// Owns serial access to the encoder and driver's frame state with a 2-stage encode -> USB pipeline.
/// Bounds scheduled work by `maxInFlight` plus one unscheduled latest frame.
/// Neither encoding nor USB writes run on the capture thread.
public final class DL3AsyncTransferQueue: @unchecked Sendable {
    private static let maxCoalescedPayloadBytes = 4064

    private struct Frame: @unchecked Sendable {
        let texture: MTLTexture
        let dirtyRects: [CGRect]
        let width: Int
        let height: Int
        let source: AnyObject?
        var forcesFullFrame: Bool
        var skippedGrid: DirtyGroupGrid?

        init(texture: MTLTexture, dirtyRects: [CGRect], width: Int, height: Int, source: AnyObject?) {
            self.texture = texture
            self.dirtyRects = dirtyRects
            self.width = width
            self.height = height
            self.source = source
            self.forcesFullFrame = dirtyRects.isEmpty
        }

        mutating func recoverDamage(from superseded: Frame) {
            guard width == superseded.width && height == superseded.height else {
                forcesFullFrame = true
                skippedGrid = nil
                return
            }
            if forcesFullFrame || superseded.forcesFullFrame {
                forcesFullFrame = true
                skippedGrid = nil
                return
            }
            var grid = superseded.skippedGrid ?? DirtyGroupGrid(frameWidth: width, frameHeight: height)
            for rect in superseded.dirtyRects {
                grid.insert(rect)
            }
            if !grid.isEmpty {
                if var existing = skippedGrid {
                    existing.formUnion(grid)
                    skippedGrid = existing
                } else {
                    skippedGrid = grid
                }
            }
        }
    }

    private final class FrameBox: @unchecked Sendable {
        private var frame: Frame?
        init(_ frame: Frame) { self.frame = frame }
        func take() -> Frame? {
            let taken = frame
            frame = nil
            return taken
        }
    }

    private enum EncodedPayload {
        case empty
        case blocks([DL3DataBlock])
        case coalesced([Data])
        case encodeFailed(Error)
        case skippedDueToPriorError
    }

    private struct EncodedSubmission: @unchecked Sendable {
        let payload: EncodedPayload
        let encodeMs: Double?
    }

    private let sink: DL3VideoSink
    private let encoder: DL3FrameEncoderProtocol
    private let driver: DL3DoubleBufferDriver
    private let timeoutMs: UInt32
    private let baseChannel: UInt8
    private let onError: ((Error) -> Void)?
    private let encodeQueue = DispatchQueue(
        label: "maclink.display-encode",
        qos: .userInitiated,
        autoreleaseFrequency: .workItem
    )
    private let usbQueue = DispatchQueue(
        label: "maclink.display-usb",
        qos: .userInitiated,
        autoreleaseFrequency: .workItem
    )
    private let workerKey = DispatchSpecificKey<Bool>()
    private let slots: DispatchSemaphore
    private let usbInFlightSlots = DispatchSemaphore(value: 1)
    private let outstanding = DispatchGroup()
    private let lock = NSLock()
    private var pending: Frame?
    private var stopped = false
    private var encodeHalted = false
    private var failure: Error?
    private var firstSubmission: UInt64?
    private var counters = PipelineMetrics()

    public init(
        sink: DL3VideoSink,
        encoder: DL3FrameEncoderProtocol,
        driver: DL3DoubleBufferDriver = DL3DoubleBufferDriver(),
        maxInFlight: Int = 1,
        timeoutMs: UInt32 = 1_000,
        baseChannel: UInt8 = 0,
        onError: ((Error) -> Void)? = nil
    ) {
        precondition(maxInFlight > 0, "The transfer queue needs at least one in-flight slot")
        self.sink = sink
        self.encoder = encoder
        self.driver = driver
        self.timeoutMs = timeoutMs
        self.baseChannel = baseChannel
        self.onError = onError
        slots = DispatchSemaphore(value: maxInFlight)
        encodeQueue.setSpecific(key: workerKey, value: true)
        usbQueue.setSpecific(key: workerKey, value: true)
    }

    public var metrics: PipelineMetrics { lock.withLock { counters } }

    /// A failed encode/write closes the queue. A partial USB frame may have advanced the hardware
    /// bank independently of the host; reinitialize the stream before creating a replacement queue.
    public var lastError: Error? { lock.withLock { failure } }

    /// Returns false once the queue is closed. Optionally retain the capture's backing owner until encoding finishes.
    @discardableResult
    public func enqueueFrame(texture: MTLTexture, dirtyRects: [CGRect], width: Int, height: Int, retaining source: AnyObject? = nil) -> Bool {
        var frame = Frame(texture: texture, dirtyRects: dirtyRects, width: width, height: height, source: source)
        lock.lock()
        guard !stopped else {
            lock.unlock()
            return false
        }
        counters.framesSubmitted += 1
        if firstSubmission == nil {
            firstSubmission = DispatchTime.now().uptimeNanoseconds
        }
        if slots.wait(timeout: .now()) == .success {
            outstanding.enter()
            schedule(frame)
            lock.unlock()
        } else {
            let superseded = pending
            if let superseded {
                counters.framesDropped += 1
                frame.recoverDamage(from: superseded)
            } else {
                outstanding.enter()
            }
            pending = frame
            lock.unlock()
            withExtendedLifetime(superseded) {}
        }
        return true
    }

    /// Waits for accepted work to finish. Does not block when called by the encoder or sink on either pipeline queue.
    public func drain() {
        if DispatchQueue.getSpecific(key: workerKey) == nil {
            outstanding.wait()
        }
    }

    /// Closes admission and drains accepted work. On either pipeline queue, closes admission without waiting for itself.
    public func stop() {
        lock.withLock { stopped = true }
        drain()
    }

    // The caller holds the lock. Submitting under that lock preserves capture order across frame producers.
    private func schedule(_ frame: Frame) {
        let box = FrameBox(frame)
        encodeQueue.async {
            let submission = autoreleasepool { () -> EncodedSubmission in
                guard let current = box.take() else {
                    return EncodedSubmission(payload: .skippedDueToPriorError, encodeMs: nil)
                }
                return self.encodeStage(current)
            }
            // `current` (and its `CVPixelBuffer` source) is released BEFORE waiting for Stage 2,
            // preventing ScreenCaptureKit IOSurface pool starvation during USB bulk DMA.
            self.usbInFlightSlots.wait()
            self.usbQueue.async {
                autoreleasepool {
                    self.transmitStage(submission)
                }
            }
        }
    }

    private func encodeStage(_ frame: Frame) -> EncodedSubmission {
        let shouldSkip = lock.withLock { failure != nil || encodeHalted }
        guard !shouldSkip else {
            return EncodedSubmission(payload: .skippedDueToPriorError, encodeMs: nil)
        }
        let encodeStart = DispatchTime.now().uptimeNanoseconds
        do {
            let dirtyRects: [CGRect]
            if frame.forcesFullFrame {
                dirtyRects = []
            } else if let grid = frame.skippedGrid, !grid.isEmpty {
                dirtyRects = frame.dirtyRects + grid.coalescedRects()
            } else {
                dirtyRects = frame.dirtyRects
            }

            if sink.supportsCoalescedPayloads {
                let maybePayloads = try withExtendedLifetime(frame.source) {
                    try encoder.encodeDirtyPacketPayloads(
                        texture: frame.texture,
                        dirtyRects: dirtyRects,
                        width: frame.width,
                        height: frame.height,
                        maxPayloadBytes: Self.maxCoalescedPayloadBytes
                    )
                }
                if var payloads = maybePayloads {
                    if payloads.isEmpty {
                        let encodeEnd = DispatchTime.now().uptimeNanoseconds
                        return EncodedSubmission(
                            payload: .empty,
                            encodeMs: Double(encodeEnd &- encodeStart) / 1_000_000
                        )
                    }
                    driver.appendPresentBlocks(to: &payloads, maxPayloadBytes: Self.maxCoalescedPayloadBytes)
                    let encodeEnd = DispatchTime.now().uptimeNanoseconds
                    return EncodedSubmission(
                        payload: .coalesced(payloads),
                        encodeMs: Double(encodeEnd &- encodeStart) / 1_000_000
                    )
                }
            }

            let groups = try withExtendedLifetime(frame.source) {
                try encoder.encodeDirtyFrame(
                    texture: frame.texture,
                    dirtyRects: dirtyRects,
                    width: frame.width,
                    height: frame.height
                )
            }
            if groups.isEmpty {
                let encodeEnd = DispatchTime.now().uptimeNanoseconds
                return EncodedSubmission(
                    payload: .empty,
                    encodeMs: Double(encodeEnd &- encodeStart) / 1_000_000
                )
            }
            let blocks = driver.buildFrameBlocks(tileGroups: groups)
            let encodeEnd = DispatchTime.now().uptimeNanoseconds
            return EncodedSubmission(
                payload: .blocks(blocks),
                encodeMs: Double(encodeEnd &- encodeStart) / 1_000_000
            )
        } catch let encodeError {
            // Immediately halt Stage 1 & stop accepting new frames so Frame N+1 does not waste a
            // full Metal encode or mutate encoder/bank state before Stage 2 reports this failure.
            lock.withLock {
                encodeHalted = true
                stopped = true
            }
            let encodeEnd = DispatchTime.now().uptimeNanoseconds
            return EncodedSubmission(
                payload: .encodeFailed(encodeError),
                encodeMs: Double(encodeEnd &- encodeStart) / 1_000_000
            )
        }
    }

    private func transmitStage(_ submission: EncodedSubmission) {
        var usbStart: UInt64?
        var bytes: Int?
        var error: Error?

        if lastError == nil {
            switch submission.payload {
            case .skippedDueToPriorError:
                break
            case let .encodeFailed(encodeError):
                error = encodeError
            case .empty:
                usbStart = DispatchTime.now().uptimeNanoseconds
                bytes = 0
            case let .blocks(blocks):
                usbStart = DispatchTime.now().uptimeNanoseconds
                do {
                    bytes = try sink.sendRoutedVideoBlocks(blocks, baseChannel: baseChannel, timeoutMs: timeoutMs)
                } catch let transferError {
                    error = transferError
                }
            case let .coalesced(payloads):
                usbStart = DispatchTime.now().uptimeNanoseconds
                do {
                    bytes = try sink.sendCoalescedVideoPayloads(payloads, baseChannel: baseChannel, timeoutMs: timeoutMs)
                } catch let transferError {
                    error = transferError
                }
            }
        }

        let finished = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        if let encodeMs = submission.encodeMs {
            counters.lastEncodeMs = encodeMs
        }
        if let usbStart {
            counters.lastUSBMs = Double(finished &- usbStart) / 1_000_000
        }
        if let bytes {
            counters.framesSent += 1
            counters.bytesSent += bytes
            if let firstSubmission, finished > firstSubmission {
                counters.effectiveFPS = Double(counters.framesSent) * 1_000_000_000 / Double(finished - firstSubmission)
            }
        } else {
            counters.framesDropped += 1
        }

        let discarded: Frame?
        var errorToReport: Error?
        if let error {
            if failure == nil {
                failure = error
                errorToReport = error
            }
            stopped = true
            discarded = pending
            if discarded != nil {
                pending = nil
                counters.framesDropped += 1
                outstanding.leave()
            }
        } else {
            discarded = nil
        }
        if let next = pending {
            pending = nil
            schedule(next) // Transfer this slot; the pending frame has already entered the group.
        } else {
            slots.signal()
        }
        usbInFlightSlots.signal()
        outstanding.leave()
        lock.unlock()
        if let errorToReport {
            onError?(errorToReport)
        }
        withExtendedLifetime(discarded) {}
    }
}

/// Splits groups into stable round-robin stripes. Opt into extra pipes by specifying `pipeCount`.
/// The scheduler only partitions tile writes; the caller still owns session and frame-fence ordering.
public struct DL3MultiPipeScheduler {
    public struct Batch: Equatable {
        public let baseChannel: UInt8
        public let tileGroups: [PipelineTileGroup]
        public var endpointAddress: UInt8 { DL3USBTransport.videoEndpointAddress(forChannel: baseChannel)! }
    }

    private static let channels: [UInt8] = [0x00, 0x01, 0x0a, 0x0b]
    public let pipeCount: Int

    public init(pipeCount: Int = 1) {
        precondition((1...Self.channels.count).contains(pipeCount), "DL-6950 has one to four video pipes")
        self.pipeCount = pipeCount
    }

    public func partition(tileGroups: [PipelineTileGroup]) -> [Batch] {
        let activePipes = min(pipeCount, tileGroups.count)
        guard activePipes > 0 else { return [] }
        if activePipes == 1 {
            return [Batch(baseChannel: Self.channels[0], tileGroups: tileGroups)]
        }
        return (0..<activePipes).map { index in
            var stripe: [PipelineTileGroup] = []
            stripe.reserveCapacity(1 + (tileGroups.count - 1 - index) / activePipes)
            for groupIndex in stride(from: index, to: tileGroups.count, by: activePipes) {
                stripe.append(tileGroups[groupIndex])
            }
            return Batch(baseChannel: Self.channels[index], tileGroups: stripe)
        }
    }
}
