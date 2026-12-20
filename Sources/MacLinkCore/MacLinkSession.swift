import CoreGraphics
import Foundation
import IOSurface
import Metal

/// Bridges `MetalCodec4Encoder` + `DirtyRectTilePlanner` directly into `DL3AsyncTransferQueue`.
extension MetalCodec4Encoder: DL3FrameEncoderProtocol {
    public func buildInitBlocks(width: UInt16, height: UInt16, strideBytes: UInt16) -> [DL3DataBlock] {
        buildStreamInitBlocks(width: width, height: height, strideBytes: strideBytes)
    }

    public func encodeDirtyFrame(
        texture: MTLTexture,
        dirtyRects: [CGRect],
        width: Int,
        height: Int
    ) throws -> [PipelineTileGroup] {
        let planned = DirtyRectTilePlanner.planTileRects(
            dirtyRects: dirtyRects,
            frameWidth: width,
            frameHeight: height
        )
        let rects = planned.map { Codec4TileRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height) }
        let packets = try encodeTileRects(rects, from: texture)
        return packets.map { pkt in
            PipelineTileGroup(
                tileX: pkt.rect.x,
                tileY: pkt.rect.y,
                widthTiles: pkt.rect.width,
                heightTiles: pkt.rect.height,
                payload: pkt.payload
            )
        }
    }
}

private final class RetainedCapturedFrame {
    let frame: CapturedDisplayFrame
    init(_ frame: CapturedDisplayFrame) { self.frame = frame }
}

public enum MacLinkDriverError: Error, LocalizedError {
    case metalDeviceUnavailable
    case missingDisplayTiming
    case coldDockDetected(reason: String)
    case noMonitorConnected(outputId: UInt8)
    case noMonitorConnectedOnAnyOutput
    case invalidFrameTexture(String)

    public var errorDescription: String? {
        switch self {
        case .metalDeviceUnavailable:
            return "No Metal GPU device available on this Mac."
        case .missingDisplayTiming:
            return "Unable to determine display timing for DL-6950."
        case let .coldDockDetected(reason):
            return "Cold DL-6950 dock detected before display creation: \(reason)"
        case let .noMonitorConnected(outputId):
            return "No monitor detected on DL-6950 output \(outputId)."
        case .noMonitorConnectedOnAnyOutput:
            return "No monitor detected on any DL-6950 output (0–3)."
        case let .invalidFrameTexture(reason):
            return "Invalid frame texture for display encoder: \(reason)"
        }
    }
}

/// Live-verified lossless NM32 (`0x03 RawRect`) double-buffered dirty-rect encoder for DL-6950 (`0x17e9:0x6000`).
/// Quantizes `ScreenCaptureKit` dirty rects into complete `256×8` super-tiles (`4 × 64×8` strips)
/// and tracks `prevFrameDirtyGroups ∪ curDirtyGroups` so both framebuffer banks stay coherent
/// across alternating `0x05 PresentFrame` bank flips without scanout tearing.
public final class DL3RawRectFrameEncoder: DL3FrameEncoderProtocol {
    private var hasSentFullFrame = false
    private var needsSecondBankSeed = false
    private var lastWidth = 0
    private var lastHeight = 0
    private var prevFrameDirtyGroups = Set<UInt32>()
    private var scratchRegion = Data()

    public init() {}

    public func reset() {
        hasSentFullFrame = false
        needsSecondBankSeed = false
        lastWidth = 0
        lastHeight = 0
        prevFrameDirtyGroups.removeAll(keepingCapacity: true)
        scratchRegion = Data()
    }

    public func buildInitBlocks(width: UInt16, height: UInt16, strideBytes: UInt16) -> [DL3DataBlock] {
        [
            .decoderInit(version: 0x0208),
            .streamConfig(width: width, height: height, strideBytes: strideBytes, pixelFormat: 1, codec4: true),
            .tileConfig(enabled: true, scaleX: 8, scaleY: 8),
            Codec4QuantTable.balanced.toDL3QuantBlock(),
        ] + Codec4HuffmanSet().toDL3HuffmanBlocks()
    }

    public func encodeDirtyFrame(
        texture: MTLTexture,
        dirtyRects: [CGRect],
        width: Int,
        height: Int
    ) throws -> [PipelineTileGroup] {
        guard width > 0, height > 0 else { return [] }
        guard width <= texture.width, height <= texture.height else {
            throw MacLinkDriverError.invalidFrameTexture(
                "Requested region \(width)x\(height) exceeds texture bounds \(texture.width)x\(texture.height)."
            )
        }
        guard texture.pixelFormat == .bgra8Unorm else {
            throw MacLinkDriverError.invalidFrameTexture(
                "Unsupported pixelFormat \(texture.pixelFormat.rawValue); expected bgra8Unorm."
            )
        }
        guard texture.storageMode != .private else {
            throw MacLinkDriverError.invalidFrameTexture(
                "Cannot read CPU pixels from a private-storage Metal texture."
            )
        }
        let fullRect = CGRect(x: 0, y: 0, width: width, height: height)
        let dimsChanged = width != lastWidth || height != lastHeight
        let forceFull = !hasSentFullFrame || dimsChanged || dirtyRects.isEmpty
        if forceFull {
            hasSentFullFrame = true
            needsSecondBankSeed = true
            lastWidth = width
            lastHeight = height
            prevFrameDirtyGroups.removeAll(keepingCapacity: true)
        }

        let maxGroups = (width + 255) / 256
        let maxRows = (height + 7) / 8

        var curDirtyGroups = Set<UInt32>()
        if forceFull {
            curDirtyGroups.reserveCapacity(maxGroups * maxRows)
            for row in 0..<maxRows {
                for grp in 0..<maxGroups {
                    curDirtyGroups.insert((UInt32(row) << 16) | UInt32(grp))
                }
            }
        } else {
            for r in dirtyRects {
                let c = r.intersection(fullRect).integral
                guard !c.isEmpty else { continue }
                let g0 = max(0, Int(floor(c.minX)) / 256)
                let g1 = min(maxGroups, (Int(ceil(c.maxX)) + 255) / 256)
                let r0 = max(0, Int(floor(c.minY)) / 8)
                let r1 = min(maxRows, (Int(ceil(c.maxY)) + 7) / 8)
                guard g0 < g1, r0 < r1 else { continue }
                for row in r0..<r1 {
                    for grp in g0..<g1 {
                        curDirtyGroups.insert((UInt32(row) << 16) | UInt32(grp))
                    }
                }
            }
            guard !curDirtyGroups.isEmpty else { return [] }
        }

        // For true 2-bank double-buffering, the current back bank is missing damage from the
        // immediately preceding frame (`prevFrameDirtyGroups`), and on Frame 2 needs its initial
        // full-frame seed (`needsSecondBankSeed`).
        let groupsToWrite: Set<UInt32>
        if !forceFull && needsSecondBankSeed {
            needsSecondBankSeed = false
            var all = Set<UInt32>(minimumCapacity: maxGroups * maxRows)
            for row in 0..<maxRows {
                for grp in 0..<maxGroups {
                    all.insert((UInt32(row) << 16) | UInt32(grp))
                }
            }
            groupsToWrite = all
        } else if prevFrameDirtyGroups.isEmpty || forceFull {
            groupsToWrite = curDirtyGroups
        } else {
            groupsToWrite = curDirtyGroups.union(prevFrameDirtyGroups)
        }
        prevFrameDirtyGroups = curDirtyGroups

        let sortedGroups = groupsToWrite.sorted()
        var minGroup = maxGroups
        var maxGroup = 0
        var minRow = maxRows
        var maxRow = 0
        for key in sortedGroups {
            let row = Int(key >> 16)
            let grp = Int(key & 0xffff)
            if grp < minGroup { minGroup = grp }
            if grp + 1 > maxGroup { maxGroup = grp + 1 }
            if row < minRow { minRow = row }
            if row + 1 > maxRow { maxRow = row + 1 }
        }

        var strips: [PipelineTileGroup] = []
        strips.reserveCapacity(sortedGroups.count * 4)

        let tileByteCount = 64 * 8 * 4 // 2048 bytes per exact 64×8 NM32 strip
        let tileRowBytes = 64 * 4      // 256 bytes per row

        // Lock the backing IOSurface read-only for CPU coherency while reading pixels.
        let lockedSurface = texture.iosurface
        let surfaceLocked: Bool
        if let lockedSurface {
            surfaceLocked = IOSurfaceLock(lockedSurface, .readOnly, nil) == KERN_SUCCESS
        } else {
            surfaceLocked = false
        }
        defer {
            if surfaceLocked, let lockedSurface {
                IOSurfaceUnlock(lockedSurface, .readOnly, nil)
            }
        }

        // Fast path 1: when backed by a locked non-planar IOSurface, copy directly from the
        // coherent CPU mapping (works on both Apple Silicon unified memory and Intel discrete GPUs).
        if surfaceLocked,
           let lockedSurface,
           IOSurfaceGetPlaneCount(lockedSurface) == 0,
           IOSurfaceGetWidth(lockedSurface) >= width,
           IOSurfaceGetHeight(lockedSurface) >= height,
           IOSurfaceGetBytesPerRow(lockedSurface) >= width * 4 {
            let srcBase = IOSurfaceGetBaseAddress(lockedSurface).assumingMemoryBound(to: UInt8.self)
            let srcRowBytes = IOSurfaceGetBytesPerRow(lockedSurface)
            for key in sortedGroups {
                let row = Int(key >> 16)
                let grp = Int(key & 0xffff)
                let posY = row * 8
                let validH = min(8, height - posY)
                guard validH > 0 else { continue }
                for sub in 0..<4 {
                    let posX = grp * 256 + sub * 64
                    let validW = max(0, min(64, width - posX))
                    var payload = Data(count: 1 + tileByteCount)
                    payload[0] = DL3VideoBlockOpcode.rawRect.rawValue
                    if validW > 0 {
                        payload.withUnsafeMutableBytes { dstRaw in
                            let dstBase = dstRaw.baseAddress!.assumingMemoryBound(to: UInt8.self).advanced(by: 1)
                            let copyBytes = validW * 4
                            let srcOffX = posX * 4
                            for y in 0..<validH {
                                memcpy(
                                    dstBase.advanced(by: y * tileRowBytes),
                                    srcBase.advanced(by: (posY + y) * srcRowBytes + srcOffX),
                                    copyBytes
                                )
                            }
                        }
                    }
                    strips.append(PipelineTileGroup(
                        tileX: posX,
                        tileY: posY,
                        widthTiles: 64,
                        heightTiles: 8,
                        payload: payload
                    ))
                }
            }
        } else if sortedGroups.count > 64 {
            // Fast path 2 (non-IOSurface textures): pull tight bounding region once into scratch.
            let regX0 = minGroup * 256
            let regY0 = minRow * 8
            let regX1 = min(width, maxGroup * 256)
            let regY1 = min(height, maxRow * 8)
            let regW = regX1 - regX0
            let regH = regY1 - regY0
            let regRowBytes = regW * 4
            let needed = regRowBytes * regH
            if scratchRegion.count < needed {
                scratchRegion = Data(count: needed)
            }
            scratchRegion.withUnsafeMutableBytes { raw in
                texture.getBytes(
                    raw.baseAddress!,
                    bytesPerRow: regRowBytes,
                    from: MTLRegionMake2D(regX0, regY0, regW, regH),
                    mipmapLevel: 0
                )
            }
            scratchRegion.withUnsafeBytes { raw in
                let srcBase = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                for key in sortedGroups {
                    let row = Int(key >> 16)
                    let grp = Int(key & 0xffff)
                    let posY = row * 8
                    let validH = min(8, height - posY)
                    guard validH > 0 else { continue }
                    for sub in 0..<4 {
                        let posX = grp * 256 + sub * 64
                        let validW = max(0, min(64, width - posX))
                        var payload = Data(count: 1 + tileByteCount)
                        payload[0] = DL3VideoBlockOpcode.rawRect.rawValue
                        if validW > 0 {
                            payload.withUnsafeMutableBytes { dstRaw in
                                let dstBase = dstRaw.baseAddress!.assumingMemoryBound(to: UInt8.self).advanced(by: 1)
                                let copyBytes = validW * 4
                                let srcOffX = (posX - regX0) * 4
                                let srcStartY = posY - regY0
                                for y in 0..<validH {
                                    memcpy(
                                        dstBase.advanced(by: y * tileRowBytes),
                                        srcBase.advanced(by: (srcStartY + y) * regRowBytes + srcOffX),
                                        copyBytes
                                    )
                                }
                            }
                        }
                        strips.append(PipelineTileGroup(
                            tileX: posX,
                            tileY: posY,
                            widthTiles: 64,
                            heightTiles: 8,
                            payload: payload
                        ))
                    }
                }
            }
        } else {
            for key in sortedGroups {
                let row = Int(key >> 16)
                let grp = Int(key & 0xffff)
                let posY = row * 8
                let validH = min(8, height - posY)
                guard validH > 0 else { continue }
                for sub in 0..<4 {
                    let posX = grp * 256 + sub * 64
                    let validW = max(0, min(64, width - posX))
                    var payload = Data(count: 1 + tileByteCount)
                    payload[0] = DL3VideoBlockOpcode.rawRect.rawValue
                    if validW > 0 {
                        payload.withUnsafeMutableBytes { dstRaw in
                            let dstBase = dstRaw.baseAddress!.advanced(by: 1)
                            texture.getBytes(
                                dstBase,
                                bytesPerRow: tileRowBytes,
                                from: MTLRegionMake2D(posX, posY, validW, validH),
                                mipmapLevel: 0
                            )
                        }
                    }
                    strips.append(PipelineTileGroup(
                        tileX: posX,
                        tileY: posY,
                        widthTiles: 64,
                        heightTiles: 8,
                        payload: payload
                    ))
                }
            }
        }
        return strips
    }
}

/// Inline DL-6950 Type-2 (`0x0304`) `0x40` Metal encoder adapter with 2-bank `prevDirty ∪ curDirty` tracking.
public final class DL3Type2FrameEncoder: DL3FrameEncoderProtocol {
    private let codec: MetalCodec4Encoder
    private let pixelFormat: UInt8
    private var hasSentFullFrame = false
    private var needsSecondBankSeed = false
    private var lastWidth = 0
    private var lastHeight = 0
    private var prevDirtyRects: [CGRect] = []

    public init(device: MTLDevice, quantTable: Codec4QuantTable = .dl6950Sharp, pixelFormat: UInt8 = 2) throws {
        self.codec = try MetalCodec4Encoder(device: device, quantTable: quantTable)
        self.pixelFormat = pixelFormat
    }

    public func reset() {
        hasSentFullFrame = false
        needsSecondBankSeed = false
        lastWidth = 0
        lastHeight = 0
        prevDirtyRects = []
    }

    public func buildInitBlocks(width: UInt16, height: UInt16, strideBytes: UInt16) -> [DL3DataBlock] {
        codec.buildType2InitBlocks(width: width, height: height, strideBytes: strideBytes, pixelFormat: pixelFormat)
    }

    private struct DamagePlan {
        let curClipped: [CGRect]
        let rectsToEncode: [CGRect]
        let nextNeedsSecondBankSeed: Bool
    }

    private func planDamage(dirtyRects: [CGRect], width: Int, height: Int) -> DamagePlan? {
        guard width > 0, height > 0 else { return nil }
        let fullRect = CGRect(x: 0, y: 0, width: width, height: height)
        let dimsChanged = width != lastWidth || height != lastHeight
        let forceFull = !hasSentFullFrame || dimsChanged || dirtyRects.isEmpty

        // DL-6950 DRAM writes operate on 256px super-blocks (4 × 64px Type-2 groups); writing a
        // partial 64px group at posX % 256 != 0 corrupts the remaining strips up to the next 256px
        // boundary (tearing to the right of the cursor/menu). Snap horizontal damage to 256px multiples.
        let curClipped: [CGRect]
        if forceFull {
            curClipped = []
        } else {
            curClipped = dirtyRects.compactMap { r in
                let c = r.intersection(fullRect).integral
                guard !c.isEmpty else { return nil }
                let x0 = Int(c.minX) & ~255
                let x1 = min(width, (Int(c.maxX) + 255) & ~255)
                guard x1 > x0 else { return nil }
                return CGRect(x: x0, y: Int(c.minY), width: x1 - x0, height: Int(c.height))
            }
            guard !curClipped.isEmpty else { return nil }
        }

        let nextNeedsSecondBankSeed: Bool
        let rectsToEncode: [CGRect]
        if forceFull {
            nextNeedsSecondBankSeed = true
            rectsToEncode = [] // Empty means full frame in `encodeType2DirtyBlocks` / `encodeType2CoalescedPayloads`.
        } else if needsSecondBankSeed {
            nextNeedsSecondBankSeed = false
            rectsToEncode = []
        } else {
            nextNeedsSecondBankSeed = false
            rectsToEncode = prevDirtyRects.isEmpty ? curClipped : (curClipped + prevDirtyRects)
        }

        return DamagePlan(
            curClipped: curClipped,
            rectsToEncode: rectsToEncode,
            nextNeedsSecondBankSeed: nextNeedsSecondBankSeed
        )
    }

    private func commitDamagePlan(_ plan: DamagePlan, width: Int, height: Int) {
        hasSentFullFrame = true
        needsSecondBankSeed = plan.nextNeedsSecondBankSeed
        lastWidth = width
        lastHeight = height
        prevDirtyRects = plan.curClipped
    }

    public func encodeDirtyFrame(
        texture: MTLTexture,
        dirtyRects: [CGRect],
        width: Int,
        height: Int
    ) throws -> [PipelineTileGroup] {
        guard let plan = planDamage(dirtyRects: dirtyRects, width: width, height: height) else {
            return []
        }

        let blocks = try codec.encodeType2DirtyBlocks(
            texture: texture,
            dirtyRects: plan.rectsToEncode,
            width: width,
            height: height,
            pixelFormat: pixelFormat
        )

        // Commit double-buffer tracking state only after encoding succeeds.
        commitDamagePlan(plan, width: width, height: height)

        var tagged: [PipelineTileGroup] = []
        tagged.reserveCapacity(blocks.count)
        for blk in blocks {
            var payload = Data(capacity: 1 + blk.body.count)
            payload.append(DL3VideoBlockOpcode.codec4TileGroup.rawValue)
            payload.append(blk.body)
            tagged.append(PipelineTileGroup(tileX: 0, tileY: 0, widthTiles: 0, heightTiles: 0, payload: payload))
        }
        return tagged
    }

    public func encodeDirtyPacketPayloads(
        texture: MTLTexture,
        dirtyRects: [CGRect],
        width: Int,
        height: Int,
        maxPayloadBytes: Int
    ) throws -> [Data]? {
        guard let plan = planDamage(dirtyRects: dirtyRects, width: width, height: height) else {
            return []
        }

        let payloads = try codec.encodeType2CoalescedPayloads(
            texture: texture,
            dirtyRects: plan.rectsToEncode,
            width: width,
            height: height,
            pixelFormat: pixelFormat,
            maxPayloadBytes: maxPayloadBytes
        )

        // Commit double-buffer tracking state only after encoding succeeds.
        commitDamagePlan(plan, width: width, height: height)
        return payloads
    }
}

/// Pure output-probing policy for discovering which DL-6950 dock output (`0...3`) has a monitor attached.
public enum DL3OutputDiscovery {
    public enum ProbeState: Equatable {
        case connected
        case disconnected
        case unknown
    }

    public static let defaultCandidateOutputs: [UInt8] = [0, 1, 2, 3]

    /// Returns outputs in probe order: `preferredOutputId` first (zero extra latency when connected),
    /// followed by remaining standard dock outputs `0...3` when `autoDetect` is enabled.
    public static func probeOrder(preferredOutputId: UInt8, autoDetect: Bool) -> [UInt8] {
        guard autoDetect else { return [preferredOutputId] }
        var order: [UInt8] = [preferredOutputId]
        for candidate in defaultCandidateOutputs where !order.contains(candidate) {
            order.append(candidate)
        }
        return order
    }

    /// Classifies an output from its `OutputStatus (0x20)` payload and parsed EDID.
    public static func classify(statusPayload: Data?, edid: EDIDSummary?) -> ProbeState {
        if edid != nil {
            return .connected
        }
        if let payload = statusPayload, payload.count >= 3 {
            let statusByte = payload[payload.index(payload.startIndex, offsetBy: 2)]
            return (statusByte & 0x01) != 0 ? .connected : .disconnected
        }
        return .unknown
    }
}

/// End-to-end native macOS userspace display driver for DisplayLink DL-6950 (`0x17e9:0x6000`).
/// Connects `CGVirtualDisplay` -> zero-copy `ScreenCaptureKit` (`IOSurface -> MTLStorageModeShared`)
/// -> either lossless NM32 `0x03 RawRect` or DL-6950 Type-2 (`0x0304`) Metal `0x40` encoder
/// -> 2-bank `DL3DoubleBufferDriver` + `DL3AsyncTransferQueue` + pipelined async IOKit USB bulk pipes.
public final class MacLinkNativeDriver {
    public struct Options {
        public var productID: UInt16
        public var outputId: UInt8
        public var autoDetectOutput: Bool
        public var headId: UInt8
        public var force60Hz: Bool
        /// Explicit native refresh rate in Hz (`nil` = Auto, choosing the highest EDID timing within link limits).
        public var targetRefreshHz: UInt16?
        public var hiDPI: Bool?
        public var quantTable: Codec4QuantTable
        public var showsCursor: Bool
        public var useType2Codec: Bool
        public var preflightWarmCheck: Bool
        public var knownWarmBootEpoch: TimeInterval?
        public var recentlyHotplugged: Bool

        public init(
            productID: UInt16 = 0x6000,
            outputId: UInt8 = 0,
            autoDetectOutput: Bool = true,
            headId: UInt8 = 0,
            force60Hz: Bool = false,
            targetRefreshHz: UInt16? = nil,
            hiDPI: Bool? = nil,
            quantTable: Codec4QuantTable = .dl6950Sharp,
            showsCursor: Bool = true,
            useType2Codec: Bool = true,
            preflightWarmCheck: Bool = true,
            knownWarmBootEpoch: TimeInterval? = nil,
            recentlyHotplugged: Bool = false
        ) {
            self.productID = productID
            self.outputId = outputId
            self.autoDetectOutput = autoDetectOutput
            self.headId = headId
            self.force60Hz = force60Hz
            self.targetRefreshHz = targetRefreshHz
            self.hiDPI = hiDPI
            self.quantTable = quantTable
            self.showsCursor = showsCursor
            self.useType2Codec = useType2Codec
            self.preflightWarmCheck = preflightWarmCheck
            self.knownWarmBootEpoch = knownWarmBootEpoch
            self.recentlyHotplugged = recentlyHotplugged
        }
    }

    public let options: Options
    public var onLog: ((String) -> Void)?
    public private(set) var detectedSerialNumber: String?
    public private(set) var detectedBootEpoch: TimeInterval?
    public private(set) var activeOutputId: UInt8?
    public private(set) var availableRefreshRatesHz: [UInt16] = []
    private let device: MTLDevice
    private let encoder: DL3FrameEncoderProtocol
    private var transport: DL3USBTransport?
    private var videoSink: DL3VideoSink?
    private var displayManager: VirtualDisplayManager?
    private var capture: ZeroCopyScreenCapture?
    private var transferQueue: DL3AsyncTransferQueue?
    private var keepaliveTimer: DispatchSourceTimer?
    private let keepaliveQueue = DispatchQueue(
        label: "maclink.map-keepalive",
        qos: .userInitiated,
        autoreleaseFrequency: .workItem
    )
    private let driver = DL3DoubleBufferDriver()
    private let startLock = NSLock()
    private var startCancelled = false
    private var headActivated = false
    private let captureErrorLock = NSLock()
    private var captureError: Error?
    private var keepaliveError: Error?
    private var captureErrorHandler: ((Error) -> Void)?
    private var transferErrorHandler: ((Error) -> Void)?

    public init(options: Options = Options()) throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw MacLinkDriverError.metalDeviceUnavailable
        }
        self.options = options
        self.device = device
        if options.useType2Codec {
            self.encoder = try DL3Type2FrameEncoder(device: device, quantTable: options.quantTable, pixelFormat: 2)
        } else {
            self.encoder = DL3RawRectFrameEncoder()
        }
    }

    public var metrics: PipelineMetrics {
        transferQueue?.metrics ?? PipelineMetrics()
    }

    public var lastTransferError: Error? {
        transferQueue?.lastError ?? captureErrorLock.withLock { keepaliveError }
    }

    public var lastCaptureError: Error? {
        captureErrorLock.withLock { captureError }
    }

    public var onCaptureError: ((Error) -> Void)? {
        get { captureErrorLock.withLock { captureErrorHandler } }
        set { captureErrorLock.withLock { captureErrorHandler = newValue } }
    }

    public var onTransferError: ((Error) -> Void)? {
        get { captureErrorLock.withLock { transferErrorHandler } }
        set { captureErrorLock.withLock { transferErrorHandler = newValue } }
    }

    /// Aborts an in-progress `start()` immediately by closing the active USB transport.
    public func cancelStart() {
        let activeTransport = startLock.withLock { () -> DL3USBTransport? in
            startCancelled = true
            return transport
        }
        activeTransport?.close()
    }

    private func checkStartNotCancelled() throws {
        if Task.isCancelled || startLock.withLock({ startCancelled }) {
            throw CancellationError()
        }
    }

    public func start() async throws -> (displayID: CGDirectDisplayID, timing: DL3VideoModeTiming) {
        startLock.withLock {
            startCancelled = false
            headActivated = false
        }
        captureErrorLock.withLock {
            captureError = nil
            keepaliveError = nil
        }
        driver.reset()
        encoder.reset()

        do {
            return try await startSession()
        } catch {
            await stop()
            throw error
        }
    }

    private func startSession() async throws -> (displayID: CGDirectDisplayID, timing: DL3VideoModeTiming) {
        try checkStartNotCancelled()
        let transport = try DL3USBTransport(productID: options.productID)
        let alreadyCancelled = startLock.withLock { () -> Bool in
            self.transport = transport
            return startCancelled
        }
        if alreadyCancelled {
            transport.close()
            throw CancellationError()
        }
        self.detectedSerialNumber = transport.serialNumber.isEmpty ? nil : transport.serialNumber
        self.detectedBootEpoch = nil
        self.activeOutputId = nil
        self.availableRefreshRatesHz = []

        _ = try transport.performResetHandshake()
        try transport.openControlSessions(outSeq: 0, inSeq: 1)
        try transport.sendInitialMap()

        // Pre-flight cold/warm check BEFORE touching SetMode or creating CGVirtualDisplay (zero screen flashes).
        var uptimeSeconds: TimeInterval?
        var bootEpoch: TimeInterval?
        if let q73 = try? transport.sendRPC({ DL3RPCMessage.queryUptime73(seq: $0) }, timeoutMs: 1000).rpcReply,
           q73.replyStatus == 0x0000,
           let parsedUptime = DL3RPCMessage.parseUptimeSeconds(fromQuery73Payload: q73.payload) {
            uptimeSeconds = parsedUptime
            let epoch = DisplayLinkBootEpochPolicy.estimatedBootEpoch(uptimeSeconds: parsedUptime)
            bootEpoch = epoch
            self.detectedBootEpoch = epoch
        }

        if options.preflightWarmCheck {
            if let bootEpoch,
               let knownWarm = options.knownWarmBootEpoch,
               DisplayLinkBootEpochPolicy.isSameBootSession(bootEpochA: bootEpoch, bootEpochB: knownWarm) {
                onLog?(String(
                    format: "Pre-flight warm check: cached warm boot session (uptime=%.2fs) — skipping EP 0x08 probe",
                    uptimeSeconds ?? 0
                ))
            } else if let uptimeSeconds,
                      let bootEpoch,
                      DisplayLinkBootEpochPolicy.isFreshColdBoot(
                        uptimeSeconds: uptimeSeconds,
                        bootEpoch: bootEpoch,
                        savedWarmBootEpoch: options.knownWarmBootEpoch,
                        recentlyHotplugged: options.recentlyHotplugged
                      ) {
                let reason = String(format: "fresh hotplug boot (uptime=%.2fs)", uptimeSeconds)
                onLog?("Pre-flight warm check: COLD (\(reason)) — skipping display creation")
                throw MacLinkDriverError.coldDockDetected(reason: reason)
            } else {
                let t0 = DispatchTime.now().uptimeNanoseconds
                let warm = try transport.probeVideoPipeWarm(timeoutMs: 60)
                let probeMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
                if !warm {
                    let reason = String(
                        format: "EP 0x08 stalled before display creation (%.1fms, uptime=%.2fs)",
                        probeMs, uptimeSeconds ?? -1
                    )
                    onLog?("Pre-flight warm check: COLD (\(reason))")
                    throw MacLinkDriverError.coldDockDetected(reason: reason)
                }
                onLog?(String(
                    format: "Pre-flight warm check: WARM (EP 0x08 drained 64KB in %.2fms, uptime=%.2fs)",
                    probeMs, uptimeSeconds ?? -1
                ))
                // Re-initialize clean DL3 control sessions after the bare EP 0x08 drain probe.
                _ = try transport.performResetHandshake()
                try transport.openControlSessions(outSeq: 0, inSeq: 1)
                try transport.sendInitialMap()
            }
        }

        func checkedRPC(
            _ name: String,
            acceptedStatuses: Set<UInt16> = [0x0000],
            _ builder: (UInt16) -> DL3RPCMessage
        ) throws -> DL3RPCMessage {
            let res = try transport.sendRPC(builder, timeoutMs: 3000)
            guard let reply = res.rpcReply else {
                onLog?("RPC \(name) -> NO REPLY")
                throw DL3DisplayPipelineError.missingRPCReply(opcode: res.request.opcode)
            }
            let status = reply.replyStatus
            onLog?(String(format: "RPC %@ -> status=0x%04x len=%dB", name, status, reply.payload.count))
            guard acceptedStatuses.contains(status) else {
                throw DL3DisplayPipelineError.rpcRejected(opcode: reply.opcode, status: status)
            }
            return reply
        }

        // Early cold-connect status check (RPC 0x76).
        _ = try? checkedRPC("QueryStatus76(0x76)") { DL3RPCMessage.queryStatus76(seq: $0) }

        // Single-pass DL-6950 bring-up matching live-verified `test-box` order:
        // Query30 -> SetHeadResources -> DeviceEnable -> OutputPower/Hotplug/4c/4b -> GetEDID
        // -> BindOutputToHead -> SetMode -> Vsync off -> D0 -> Unblank -> openVideoChannel -> Init blocks.
        let q30Reply = try checkedRPC("Query30(0x30)") { DL3RPCMessage.queryHeadResources(seq: $0) }
        guard let alloc = DL3RPCMessage.headResourceAllocation(
            fromQuery30Payload: q30Reply.payload,
            headId: options.headId,
            shared: true
        ) else {
            throw DL3DisplayPipelineError.shortQuery30Reply(byteCount: q30Reply.payload.count)
        }
        _ = try checkedRPC("SetHeadResources(0x31 p=\(alloc.resourceParam) s=\(alloc.start) c=\(alloc.count))") {
            DL3RPCMessage.setHeadResources(
                headId: options.headId,
                resourceParam: alloc.resourceParam,
                start: alloc.start,
                count: alloc.count,
                seq: $0
            )
        }
        _ = try checkedRPC("DeviceEnable(0x0b)") { DL3RPCMessage.setDeviceEnable(true, seq: $0) }
        // Send device control RPC 0x07 [01] after DeviceEnable (0x0b) and SetHeadResources (0x31).
        _ = try? checkedRPC("DeviceCtrl07(0x07=1)") { DL3RPCMessage.setDeviceCtrl07(true, seq: $0) }
        // Probe preferred output first (zero extra latency when connected); if disconnected and
        // `autoDetectOutput` is enabled, scan remaining dock outputs `0...3` automatically.
        let candidateOutputs = DL3OutputDiscovery.probeOrder(
            preferredOutputId: options.outputId,
            autoDetect: options.autoDetectOutput
        )
        var selectedOutputId: UInt8?
        var fallbackUnknownOutput: UInt8?
        var parsedEDID: EDIDSummary?

        for candidate in candidateOutputs {
            try checkStartNotCancelled()
            let suffix = candidate == options.outputId ? "" : " out=\(candidate)"
            var poweredOn = false
            do {
                // The dock returns 0x000a if the output is already in D0.
                _ = try checkedRPC("SetOutputPower(0x40\(suffix))", acceptedStatuses: [0x0000, 0x000a]) {
                    DL3RPCMessage.setOutputPower(outputId: candidate, enabled: true, seq: $0)
                }
                poweredOn = true
                _ = try checkedRPC("SetOutputHotplug(0x2a\(suffix))") {
                    DL3RPCMessage.setOutputHotplug(outputId: candidate, enabled: true, seq: $0)
                }
                _ = try checkedRPC("SetOutputEnable4c(0x4c\(suffix))") {
                    DL3RPCMessage.setOutputEnable4c(outputId: candidate, enabled: true, seq: $0)
                }
                _ = try checkedRPC("SetOutputEnable4b(0x4b\(suffix))") {
                    DL3RPCMessage.setOutputEnable4b(outputId: candidate, enabled: true, seq: $0)
                }
            } catch DL3DisplayPipelineError.rpcRejected where options.autoDetectOutput && candidateOutputs.count > 1 {
                if poweredOn {
                    _ = try? checkedRPC("SetOutputPower(0x40\(suffix)=off)", acceptedStatuses: [0x0000, 0x000a]) {
                        DL3RPCMessage.setOutputPower(outputId: candidate, enabled: false, seq: $0)
                    }
                }
                onLog?("Output \(candidate) unsupported/rejected during scan; trying next output")
                continue
            }

            try await Task.sleep(nanoseconds: 150_000_000)
            try checkStartNotCancelled()
            let outputStatusReply = try? checkedRPC("OutputStatus(0x20\(suffix))") {
                DL3RPCMessage.getOutputStatus(outputId: candidate, seq: $0)
            }
            var candidateEDID: EDIDSummary?
            if let edidReply = try? checkedRPC("GetEDID(0x21\(suffix))", {
                DL3RPCMessage.getEdid(outputId: candidate, seq: $0)
            }) {
                candidateEDID = EDIDSummary.parse(edidReply.payload)
            }

            switch DL3OutputDiscovery.classify(statusPayload: outputStatusReply?.payload, edid: candidateEDID) {
            case .connected:
                selectedOutputId = candidate
                parsedEDID = candidateEDID
            case .unknown:
                // Only treat an unknown status as a fallback when pinned to one output, or when
                // OutputStatus itself succeeded (avoiding phantom displays on unsupported/erroring ports).
                if !options.autoDetectOutput || outputStatusReply != nil {
                    fallbackUnknownOutput = fallbackUnknownOutput ?? candidate
                } else {
                    _ = try? checkedRPC("SetOutputPower(0x40\(suffix)=off)", acceptedStatuses: [0x0000, 0x000a]) {
                        DL3RPCMessage.setOutputPower(outputId: candidate, enabled: false, seq: $0)
                    }
                }
            case .disconnected:
                if options.autoDetectOutput {
                    _ = try? checkedRPC("SetOutputPower(0x40\(suffix)=off)", acceptedStatuses: [0x0000, 0x000a]) {
                        DL3RPCMessage.setOutputPower(outputId: candidate, enabled: false, seq: $0)
                    }
                }
            }
            if selectedOutputId != nil || !options.autoDetectOutput {
                break
            }
        }

        guard let resolvedOutputId = selectedOutputId ?? fallbackUnknownOutput else {
            throw options.autoDetectOutput
                ? MacLinkDriverError.noMonitorConnectedOnAnyOutput
                : MacLinkDriverError.noMonitorConnected(outputId: options.outputId)
        }
        self.activeOutputId = resolvedOutputId
        if resolvedOutputId != options.outputId {
            onLog?("Auto-detected connected monitor on output \(resolvedOutputId) (preferred output \(options.outputId) was unplugged)")
        }

        let validEDIDWidth = parsedEDID?.preferredWidth.flatMap { $0 > 0 ? $0 : nil }
        let validEDIDHeight = parsedEDID?.preferredHeight.flatMap { $0 > 0 ? $0 : nil }
        let maxCodecRefreshHz: UInt16 = options.useType2Codec ? 100 : 60
        let requestedRefreshHz: UInt16? = options.targetRefreshHz ?? (options.force60Hz ? 60 : nil)
        let availableTimings = parsedEDID?.availableNativeTimings(
            headId: options.headId,
            maxRefreshHz: maxCodecRefreshHz
        ) ?? []
        var timing: DL3VideoModeTiming
        if let selected = parsedEDID?.selectTiming(
            preferredRefreshHz: requestedRefreshHz,
            headId: options.headId,
            maxRefreshHz: maxCodecRefreshHz
        ), selected.hActive > 0, selected.vActive > 0 {
            timing = selected
        } else {
            // Default to universal 1920x1080@60Hz when a connected monitor returns no readable EDID.
            let width = UInt16(clamping: validEDIDWidth ?? 1920)
            let height = UInt16(clamping: validEDIDHeight ?? 1080)
            timing = .cvtRB60Hz(headId: options.headId, width: width, height: height)
        }
        var rates = Set(availableTimings.map(\.refreshRateHz))
        rates.insert(timing.refreshRateHz)
        rates.insert(60)
        self.availableRefreshRatesHz = rates.sorted(by: >)
        if !availableTimings.isEmpty {
            let list = availableTimings.map { "\($0.refreshRateHz)Hz" }.joined(separator: ", ")
            onLog?("EDID native timings (<=600MHz, <=\(maxCodecRefreshHz)Hz): \(list)")
        }
        timing.headId = options.headId
        timing.pixelFormat = DL3VideoModeTiming.dl6950SetModePixelFormat
        timing.ifbStridePixels = DL3VideoModeTiming.dl6950FixedStrideBytes
        timing.ifbHeightLines = DL3VideoModeTiming.dl6950HeightLines
        timing.colorSpace = DL3VideoModeTiming.dl6950BitsPerChannel
        if (timing.flags & 0x0400) == 0 {
            timing.flags |= 0x0400
        }

        let initStreamWidth: UInt16 = options.useType2Codec
            ? timing.hActive
            : UInt16(min(Int(UInt16.max) & ~255, (Int(timing.hActive) + 255) & ~255))
        if !options.useType2Codec, Int(initStreamWidth) * 4 > Int(timing.ifbStridePixels) {
            throw MacLinkDriverError.invalidFrameTexture(
                "Uncompressed Raw (0x03) requires width <= \(Int(timing.ifbStridePixels) / 4)px (got \(timing.hActive)px); switch to Metal Wavelet codec."
            )
        }

        try checkStartNotCancelled()
        _ = try checkedRPC("BindOutputToHead(0x23)") {
            DL3RPCMessage.bindOutputToHead(outputId: resolvedOutputId, headId: options.headId, seq: $0)
        }
        onLog?("SetMode timing: \(timing.hActive)x\(timing.vActive)@\(timing.refreshRateHz)Hz pclk=\(timing.pixelClockHz) fmt=\(timing.pixelFormat) bpc=\(timing.colorSpace) flags=0x\(String(timing.flags, radix: 16)) stride=\(timing.ifbStridePixels) hLines=\(timing.ifbHeightLines)")
        _ = try checkedRPC("SetMode(0x22)") { DL3RPCMessage.setMode(timing, seq: $0) }
        // Keep Vsync events disabled unless actively draining EP 0x84; otherwise 100Hz Vsync packets
        // fill the control IN pipe and block keepalive RPC replies.
        _ = try checkedRPC("SetVsyncEvents(0x28=off)") { DL3RPCMessage.setVsyncEvents(headId: options.headId, enabled: false, seq: $0) }
        _ = try checkedRPC("SetPowerState(0x2e)") { DL3RPCMessage.setPowerState(headId: options.headId, state: 0, seq: $0) }
        _ = try checkedRPC("SetBlanking(0x2f)") { DL3RPCMessage.setBlanking(headId: options.headId, enabled: false, seq: $0) }
        startLock.withLock { headActivated = true }
        _ = try? checkedRPC("Keepalive(0x75=10000ms)") { DL3RPCMessage.keepalive(timeoutMs: 10_000, seq: $0) }
        // Hide any stale hardware cursor sprite left in dock RAM (ScreenCaptureKit composites the macOS cursor).
        _ = try? checkedRPC("HideHardwareCursor(0x43)", acceptedStatuses: [0x0000, 0x000a]) {
            DL3RPCMessage.setCursorPosition(headId: options.headId, x: 0, y: 0, visible: false, seq: $0)
        }

        try checkStartNotCancelled()
        // Create virtual display BEFORE opening video pipe so initBlocks (`0x08/0x0b/0x04`) flow
        // straight into Frame 1's video stream with minimal idle gap.
        let edidPreferredHz: UInt16? = parsedEDID?.preferredRefreshHz.flatMap { hz in
            guard hz.isFinite, hz >= 1.0, hz <= Double(UInt16.max) else { return nil }
            return UInt16(clamping: Int(hz.rounded()))
        }
        let overrideVirtualRefresh = (requestedRefreshHz != nil || edidPreferredHz != timing.refreshRateHz)
            ? Double(timing.refreshRateHz)
            : nil
        let displayConfig = VirtualDisplayConfig.fromEDID(
            parsedEDID,
            fallbackWidth: Int(timing.hActive),
            fallbackHeight: Int(timing.vActive),
            fallbackRefresh: Double(timing.refreshRateHz),
            preferredRefreshOverride: overrideVirtualRefresh,
            hiDPIOverride: options.hiDPI
        )
        let manager = VirtualDisplayManager(config: displayConfig)
        let displayID = try manager.create()
        self.displayManager = manager

        // Both Type-2 0x40 and RawRect 0x03 decode all rows on single Session A (`flags=0x0000`).
        let videoChannel = options.headId
        try transport.openVideoChannel(channelId: videoChannel, sessionSeq: 2, epoch: 1, sessionFlags: 0x0000)
        let activeSink: DL3VideoSink = transport
        self.videoSink = activeSink

        driver.configureBanks(strideBytes: timing.ifbStridePixels, heightLines: timing.vActive)
        var initBlocks = encoder.buildInitBlocks(
            width: initStreamWidth,
            height: timing.vActive,
            strideBytes: timing.ifbStridePixels
        )
        initBlocks.append(.blitTileGroup(flags: 0, ifbAddress: 0, tileParam: driver.bankSizeBytes))
        let initSent = try activeSink.sendRoutedVideoBlocks(initBlocks, baseChannel: videoChannel, timeoutMs: 1500)
        onLog?("Init video blocks sent (\(options.useType2Codec ? "Type-2 0x40" : "RawRect 0x03")): \(initBlocks.count) blocks (\(initSent)B): " + initBlocks.map { String(format: "0x%02x(%dB)", $0.opcode.rawValue, $0.encode().count) }.joined(separator: ", "))

        // DL-6950 hardware watchdog keepalive (`RPC 0x75`)
        // plus MAP keepalive every 2.5s (`timeoutMs / 4`).
        let logCb = self.onLog
        var consecutiveRPCFailures = 0
        var consecutiveMAPFailures = 0
        var keepaliveFailureReported = false
        let timer = DispatchSource.makeTimerSource(queue: keepaliveQueue)
        timer.schedule(deadline: .now() + 2.5, repeating: 2.5)
        timer.setEventHandler { [weak self, weak transport] in
            autoreleasepool {
                guard let self, let transport else { return }
                var latestError: Error?
                do {
                    let res = try transport.sendRPC({ DL3RPCMessage.keepalive(timeoutMs: 10_000, seq: $0) }, timeoutMs: 1500)
                    guard let reply = res.rpcReply else {
                        throw DL3DisplayPipelineError.missingRPCReply(opcode: DL3RPCOpcode.keepalive.rawValue)
                    }
                    guard reply.replyStatus == 0x0000 else {
                        throw DL3DisplayPipelineError.rpcRejected(opcode: reply.opcode, status: reply.replyStatus)
                    }
                    consecutiveRPCFailures = 0
                } catch {
                    consecutiveRPCFailures += 1
                    latestError = error
                    if consecutiveRPCFailures == 1 {
                        logCb?("Keepalive RPC error: \(error.localizedDescription)")
                    }
                }
                do {
                    try transport.sendInitialMap()
                    consecutiveMAPFailures = 0
                } catch {
                    consecutiveMAPFailures += 1
                    latestError = latestError ?? error
                    if consecutiveMAPFailures == 1 {
                        logCb?("Keepalive MAP error: \(error.localizedDescription)")
                    }
                }
                if !keepaliveFailureReported,
                   let error = latestError,
                   consecutiveRPCFailures >= 3 || consecutiveMAPFailures >= 3 {
                    keepaliveFailureReported = true
                    logCb?("Keepalive failed 3 consecutive times (\(error.localizedDescription)) — reporting transfer error")
                    let callback = self.captureErrorLock.withLock { () -> ((Error) -> Void)? in
                        self.keepaliveError = error
                        return self.transferErrorHandler
                    }
                    callback?(error)
                }
            }
        }
        timer.resume()
        self.keepaliveTimer = timer

        let queue = DL3AsyncTransferQueue(
            sink: activeSink,
            encoder: encoder,
            driver: driver,
            maxInFlight: 2,
            timeoutMs: 2500,
            baseChannel: videoChannel,
            onError: { [weak self] error in
                guard let self else { return }
                let callback = self.captureErrorLock.withLock { self.transferErrorHandler }
                callback?(error)
            }
        )
        self.transferQueue = queue

        let maxFPS = options.useType2Codec ? 100 : 60
        let targetFPS = min(maxFPS, max(1, Int(timing.refreshRateHz)))
        let screenCapture = ZeroCopyScreenCapture(
            displayID: displayID,
            device: device,
            fps: targetFPS,
            showsCursor: options.showsCursor,
            targetPixelWidth: Int(timing.hActive),
            targetPixelHeight: Int(timing.vActive),
            onError: { [weak self] error in
                guard let self else { return }
                let callback = self.captureErrorLock.withLock {
                    self.captureError = error
                    return self.captureErrorHandler
                }
                logCb?("Screen capture error: \(error.localizedDescription)")
                callback?(error)
            }
        ) { captured in
            guard captured.forceFullFrame || !captured.dirtyRects.isEmpty else { return }
            let owner = RetainedCapturedFrame(captured)
            queue.enqueueFrame(
                texture: captured.texture,
                dirtyRects: captured.forceFullFrame ? [] : captured.dirtyRects,
                width: captured.width,
                height: captured.height,
                retaining: owner
            )
        }
        self.capture = screenCapture
        try await screenCapture.start()

        return (displayID, timing)
    }

    public func stop() async {
        keepaliveTimer?.cancel()
        keepaliveTimer = nil

        let wasActivated = startLock.withLock { () -> Bool in
            let active = headActivated
            headActivated = false
            return active
        }
        let hadError = lastTransferError != nil || lastCaptureError != nil || startLock.withLock { startCancelled }
        if hadError {
            // Unblock any hung USB control/bulk I/O immediately before draining queues.
            let activeTransport = startLock.withLock { () -> DL3USBTransport? in
                let t = transport
                transport = nil
                return t
            }
            activeTransport?.close()
        }

        // Drain any in-flight keepalive tick before finishing teardown.
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            keepaliveQueue.async { cont.resume() }
        }
        if let capture {
            try? await capture.stop()
        }
        capture = nil
        transferQueue?.stop()
        transferQueue = nil
        driver.reset()
        encoder.reset()
        displayManager?.destroy()
        displayManager = nil
        videoSink = nil
        let remainingTransport = startLock.withLock { () -> DL3USBTransport? in
            let t = transport
            transport = nil
            return t
        }
        if !hadError, wasActivated, let activeTransport = remainingTransport {
            // Cleanly blank & disable head/device before closing USB so the DL-6950 flushes
            // its video decoder FIFO and puts the monitor into standby rather than freezing.
            let headId = options.headId
            _ = try? activeTransport.sendRPC({ DL3RPCMessage.setBlanking(headId: headId, enabled: true, seq: $0) }, timeoutMs: 300)
            _ = try? activeTransport.sendRPC({ DL3RPCMessage.setPowerState(headId: headId, state: 3, seq: $0) }, timeoutMs: 300)
            _ = try? activeTransport.sendRPC({ DL3RPCMessage.setDeviceEnable(false, seq: $0) }, timeoutMs: 300)
        }
        remainingTransport?.close()
        activeOutputId = nil
        availableRefreshRatesHz = []
    }
}
