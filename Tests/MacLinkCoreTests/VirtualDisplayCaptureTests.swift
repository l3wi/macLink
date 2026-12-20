import CoreFoundation
import CoreGraphics
import CoreVideo
import Foundation
import IOSurface
import Metal
import XCTest
@testable import MacLinkCore

final class VirtualDisplayCaptureTests: XCTestCase {
    private func make100HzEDID() throws -> EDIDSummary {
        var raw = Data(count: 128)
        raw.replaceSubrange(0..<12, with: [0x00, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x00, 0x1e, 0x6d, 0x11, 0x5b])
        // Synthetic little-endian 32-bit EDID serial 0x01020304 and basic size 80x33 cm.
        raw.replaceSubrange(12..<16, with: [0x04, 0x03, 0x02, 0x01])
        raw[18] = 1
        raw[19] = 4
        raw[21] = 80
        raw[22] = 33
        // 540 MHz / ((3440 + 160) × (1440 + 60)) = exactly 100 Hz, DTD size 800x334 mm.
        raw.replaceSubrange(54..<62, with: [0xf0, 0xd2, 0x70, 0xa0, 0xd0, 0xa0, 0x3c, 0x50])
        raw[66] = 0x20 // 800 & 0xff
        raw[67] = 0x4e // 334 & 0xff
        raw[68] = 0x31 // (800 >> 8) << 4 | (334 >> 8)
        raw[75] = 0xfc
        raw.replaceSubrange(77..<90, with: "LG ULTRAWIDE\n".utf8)
        raw[127] = 0 &- raw.prefix(127).reduce(UInt8(0), &+)
        return try XCTUnwrap(EDIDSummary.parse(raw))
    }

    func testConfigUsesParsedEDIDAndKeepsFallbackModes() throws {
        let edid = try make100HzEDID()
        let baseOnly = VirtualDisplayConfig.fromEDID(edid, includeScaledModes: false)
        XCTAssertEqual(baseOnly.width, 3440)
        XCTAssertEqual(baseOnly.height, 1440)
        XCTAssertEqual(baseOnly.refreshRate, 100)
        XCTAssertEqual(baseOnly.name, "LG ULTRAWIDE")
        XCTAssertEqual(baseOnly.vendorID, 0x1e6d)
        XCTAssertEqual(baseOnly.productID, 0x5b11)
        XCTAssertEqual(baseOnly.serialNumber, 0x01020304)
        XCTAssertEqual(baseOnly.physicalSizeMM, CGSize(width: 800, height: 334))
        XCTAssertTrue(baseOnly.hiDPI)
        XCTAssertEqual(baseOnly.modes, [
            VirtualDisplayModeSpec(width: 3440, height: 1440, refreshRate: 100),
            VirtualDisplayModeSpec(width: 3440, height: 1440, refreshRate: 60),
            VirtualDisplayModeSpec(width: 1720, height: 720, refreshRate: 100, hiDPI: true),
            VirtualDisplayModeSpec(width: 1720, height: 720, refreshRate: 60, hiDPI: true)
        ])

        let withScaled = VirtualDisplayConfig.fromEDID(edid)
        XCTAssertTrue(withScaled.hiDPI)
        // Native 2× HiDPI mode stays first, followed by aspect-ratio-preserving HiDPI scaled steps.
        XCTAssertEqual(withScaled.modes.first, VirtualDisplayModeSpec(width: 3440, height: 1440, refreshRate: 100))
        XCTAssertTrue(withScaled.modes.contains(VirtualDisplayModeSpec(width: 1720, height: 720, refreshRate: 100, hiDPI: true)))
        XCTAssertTrue(withScaled.modes.contains(VirtualDisplayModeSpec(width: 2294, height: 960, refreshRate: 100, hiDPI: true)))
        XCTAssertTrue(withScaled.modes.contains(VirtualDisplayModeSpec(width: 2580, height: 1080, refreshRate: 100, hiDPI: true)))
        XCTAssertTrue(withScaled.modes.contains(VirtualDisplayModeSpec(width: 3010, height: 1260, refreshRate: 100, hiDPI: true)))
        let backing = VirtualDisplayManager.requiredMaxBackingPixels(
            baseWidth: withScaled.width,
            baseHeight: withScaled.height,
            modes: withScaled.modes,
            hiDPI: withScaled.hiDPI
        )
        XCTAssertEqual(backing.width, 6020)
        XCTAssertEqual(backing.height, 2520)
    }

    func testPreferredRefreshOverridePreservesEDIDDimensionsAndHiDPI() throws {
        let config = VirtualDisplayConfig.fromEDID(
            try make100HzEDID(),
            preferredRefreshOverride: 60.0,
            includeScaledModes: false
        )
        XCTAssertEqual(config.width, 3440)
        XCTAssertEqual(config.height, 1440)
        XCTAssertEqual(config.refreshRate, 60)
        XCTAssertTrue(config.hiDPI)
        XCTAssertEqual(config.modes, [
            VirtualDisplayModeSpec(width: 3440, height: 1440, refreshRate: 60),
            VirtualDisplayModeSpec(width: 1720, height: 720, refreshRate: 60, hiDPI: true)
        ])
    }

    func testHiDPIOverrideAndScaledModesAcrossCommonMonitorResolutions() {
        // 4K 16:9 with default HiDPI includes standard macOS Retina scaled modes (including 2560×1440).
        let uhdHiDPI = VirtualDisplayConfig.fromEDID(nil, fallbackWidth: 3840, fallbackHeight: 2160, fallbackRefresh: 60)
        XCTAssertTrue(uhdHiDPI.hiDPI)
        XCTAssertTrue(uhdHiDPI.modes.contains(VirtualDisplayModeSpec(width: 1920, height: 1080, refreshRate: 60, hiDPI: true)))
        XCTAssertTrue(uhdHiDPI.modes.contains(VirtualDisplayModeSpec(width: 2560, height: 1440, refreshRate: 60, hiDPI: true)))
        XCTAssertTrue(uhdHiDPI.modes.contains(VirtualDisplayModeSpec(width: 2880, height: 1620, refreshRate: 60, hiDPI: true)))
        XCTAssertTrue(uhdHiDPI.modes.contains(VirtualDisplayModeSpec(width: 1536, height: 864, refreshRate: 60, hiDPI: true)))
        let uhdBacking = VirtualDisplayManager.requiredMaxBackingPixels(
            baseWidth: uhdHiDPI.width, baseHeight: uhdHiDPI.height, modes: uhdHiDPI.modes, hiDPI: uhdHiDPI.hiDPI
        )
        XCTAssertLessThanOrEqual(uhdBacking.width, VirtualDisplayConfig.maxBackingWidth)
        XCTAssertLessThanOrEqual(uhdBacking.height, VirtualDisplayConfig.maxBackingHeight)

        // 4K with HiDPI explicitly disabled emits pure 1× native + 1× scaled resolutions.
        let uhd1x = VirtualDisplayConfig.fromEDID(
            nil, fallbackWidth: 3840, fallbackHeight: 2160, fallbackRefresh: 60, hiDPIOverride: false
        )
        XCTAssertFalse(uhd1x.hiDPI)
        XCTAssertTrue(uhd1x.modes.allSatisfy { !$0.hiDPI })
        XCTAssertEqual(uhd1x.modes.first, VirtualDisplayModeSpec(width: 3840, height: 2160, refreshRate: 60))
        XCTAssertTrue(uhd1x.modes.contains(VirtualDisplayModeSpec(width: 2560, height: 1440, refreshRate: 60)))
        XCTAssertTrue(uhd1x.modes.contains(VirtualDisplayModeSpec(width: 1920, height: 1080, refreshRate: 60)))

        // 1080p defaults to 1× Native, but forcing HiDPI ON produces crisp 2× supersampled modes (>= 1280×720).
        let fhdDefault = VirtualDisplayConfig.fromEDID(nil, fallbackWidth: 1920, fallbackHeight: 1080, fallbackRefresh: 60)
        XCTAssertFalse(fhdDefault.hiDPI)
        let fhdHiDPI = VirtualDisplayConfig.fromEDID(
            nil, fallbackWidth: 1920, fallbackHeight: 1080, fallbackRefresh: 60, hiDPIOverride: true
        )
        XCTAssertTrue(fhdHiDPI.hiDPI)
        XCTAssertEqual(fhdHiDPI.modes.first, VirtualDisplayModeSpec(width: 1920, height: 1080, refreshRate: 60, hiDPI: true))
        XCTAssertTrue(fhdHiDPI.modes.contains(VirtualDisplayModeSpec(width: 1440, height: 810, refreshRate: 60, hiDPI: true)))
        XCTAssertTrue(fhdHiDPI.modes.contains(VirtualDisplayModeSpec(width: 1280, height: 720, refreshRate: 60, hiDPI: true)))
        XCTAssertFalse(fhdHiDPI.modes.contains(where: { $0.width < 1280 || $0.height < 720 }))
    }

    func testOutputDiscoveryProbeOrderAndClassification() throws {
        // Preferred output is always probed first; remaining outputs 0...3 follow when autoDetect is on.
        XCTAssertEqual(DL3OutputDiscovery.probeOrder(preferredOutputId: 0, autoDetect: true), [0, 1, 2, 3])
        XCTAssertEqual(DL3OutputDiscovery.probeOrder(preferredOutputId: 2, autoDetect: true), [2, 0, 1, 3])
        XCTAssertEqual(DL3OutputDiscovery.probeOrder(preferredOutputId: 1, autoDetect: false), [1])

        let connectedStatus = Data([0x05, 0x11, 0x27, 0x00]) // bit 0 of byte 2 is 1
        let unpluggedStatus = Data([0x05, 0x01, 0x60, 0x00]) // bit 0 of byte 2 is 0
        let edid = try make100HzEDID()

        XCTAssertEqual(DL3OutputDiscovery.classify(statusPayload: connectedStatus, edid: nil), .connected)
        XCTAssertEqual(DL3OutputDiscovery.classify(statusPayload: unpluggedStatus, edid: edid), .connected)
        XCTAssertEqual(DL3OutputDiscovery.classify(statusPayload: unpluggedStatus, edid: nil), .disconnected)
        XCTAssertEqual(DL3OutputDiscovery.classify(statusPayload: nil, edid: nil), .unknown)
        XCTAssertEqual(DL3OutputDiscovery.classify(statusPayload: Data([0x05, 0x01]), edid: nil), .unknown)
    }

    func testConfigUsesDefaultAndCustomDimensionsWithoutEDID() {
        let defaults = VirtualDisplayConfig.fromEDID(nil)
        let defaultsAgain = VirtualDisplayConfig.fromEDID(nil)
        XCTAssertEqual(defaults.width, 3440)
        XCTAssertEqual(defaults.height, 1440)
        XCTAssertEqual(defaults.refreshRate, 60)
        XCTAssertEqual(defaults.name, "macLink Virtual Display")
        XCTAssertNotEqual(defaults.serialNumber, 0)
        XCTAssertEqual(defaults.serialNumber, defaultsAgain.serialNumber)

        let custom = VirtualDisplayConfig.fromEDID(nil, fallbackWidth: 1366, fallbackHeight: 768, fallbackRefresh: 75)
        XCTAssertEqual(custom.width, 1366)
        XCTAssertEqual(custom.height, 768)
        XCTAssertEqual(custom.refreshRate, 75)
        XCTAssertEqual(custom.name, "macLink Virtual Display")
        XCTAssertFalse(custom.hiDPI)
        XCTAssertEqual(custom.modes, [
            VirtualDisplayModeSpec(width: 1366, height: 768, refreshRate: 75),
            VirtualDisplayModeSpec(width: 1366, height: 768, refreshRate: 60)
        ])
    }

    func testEmptyDirtyRectsCoverWholeGridWithoutOverlap() {
        let groups = DirtyRectTilePlanner.planTileRects(
            dirtyRects: [], frameWidth: 137, frameHeight: 79,
            maxGroupWidthTiles: 7, maxGroupHeightTiles: 3
        )
        let tiles = coveredTiles(groups, columns: 18, rows: 10, maxWidth: 7, maxHeight: 3)
        XCTAssertEqual(tiles, Set(0..<(18 * 10)))
    }

    func testFractionalClippedAndDuplicateRectsCoverOnlyDirtyTiles() {
        let dirty = CGRect(x: -4.25, y: -1.5, width: 12.5, height: 9.5)
        let groups = DirtyRectTilePlanner.planTileRects(
            dirtyRects: [
                dirty, dirty,
                CGRect(x: 15.75, y: 0.25, width: 1, height: 8),
                CGRect(x: 32.5, y: 16.5, width: 12, height: 4),
                CGRect(x: 40, y: 0, width: 4, height: 4),
                CGRect(x: 8, y: 10, width: 4, height: 0),
                .null
            ],
            frameWidth: 33, frameHeight: 17, maxGroupWidthTiles: 2, maxGroupHeightTiles: 3
        )
        let tiles = coveredTiles(groups, columns: 5, rows: 3, maxWidth: 2, maxHeight: 3)
        XCTAssertEqual(tiles, [0, 1, 2, 6, 7, 14])
    }

    func testAdjacentDirtyTilesMergeIntoOneGroup() {
        let groups = DirtyRectTilePlanner.planTileRects(
            dirtyRects: [
                CGRect(x: 16, y: 0, width: 16, height: 8),
                CGRect(x: 0, y: 8, width: 32, height: 8),
                CGRect(x: 0, y: 0, width: 16, height: 8)
            ], frameWidth: 64, frameHeight: 64
        )
        XCTAssertEqual(groups, [DisplayTileRect(x: 0, y: 0, width: 4, height: 2)])
    }

    func testPartialRightAndBottomEdgeTilesAreKept() {
        let groups = DirtyRectTilePlanner.planTileRects(
            dirtyRects: [CGRect(x: 1365.5, y: 768.5, width: 4, height: 4)],
            frameWidth: 1366, frameHeight: 769
        )
        XCTAssertEqual(groups, [DisplayTileRect(x: 170, y: 96, width: 1, height: 1)])
        let alignedBottom = DirtyRectTilePlanner.planTileRects(
            dirtyRects: [CGRect(x: 1365, y: 767, width: 1, height: 1)],
            frameWidth: 1366, frameHeight: 768
        )
        XCTAssertEqual(alignedBottom, [DisplayTileRect(x: 170, y: 95, width: 1, height: 1)])
    }

    func testSharedTextureReadsIOSurfaceChangesWithoutRewrapping() throws {
        #if arch(arm64)
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("This test requires a Metal device.") }
        let properties: [String: Any] = [
            kIOSurfaceWidth as String: 64,
            kIOSurfaceHeight as String: 64,
            kIOSurfaceBytesPerElement as String: 4,
            kIOSurfaceBytesPerRow as String: 256,
            kIOSurfacePixelFormat as String: kCVPixelFormatType_32BGRA
        ]
        let surface = try XCTUnwrap(IOSurfaceCreate(properties as CFDictionary))
        let first: [UInt8] = [0x12, 0x34, 0x56, 0xff]
        let last: [UInt8] = [0x78, 0x9a, 0xbc, 0xee]
        try writePixel(first, in: surface, x: 0, y: 0)
        try writePixel(last, in: surface, x: 63, y: 63)

        let texture = try ZeroCopyTextureWrapper.wrapIOSurface(surface, device: device)
        XCTAssertEqual(texture.width, 64)
        XCTAssertEqual(texture.height, 64)
        XCTAssertEqual(texture.pixelFormat, .bgra8Unorm)
        XCTAssertEqual(texture.storageMode, .shared)
        XCTAssertEqual(IOSurfaceGetID(try XCTUnwrap(texture.iosurface)), IOSurfaceGetID(surface))
        XCTAssertEqual(readPixel(texture, x: 0, y: 0), first)
        XCTAssertEqual(readPixel(texture, x: 63, y: 63), last)

        let changed: [UInt8] = [0x01, 0x23, 0x45, 0x67]
        try writePixel(changed, in: surface, x: 63, y: 63)
        XCTAssertEqual(readPixel(texture, x: 63, y: 63), changed)
        XCTAssertEqual(readPixel(texture, x: 0, y: 0), first)
        #else
        throw XCTSkip("This test exercises Apple Silicon's shared Metal storage.")
        #endif
    }

    func testRawRectEncoderRejectsIncompatibleTexturesWithoutCrashing() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("This test requires a Metal device.")
        }
        let encoder = DL3RawRectFrameEncoder()

        // 1. Out-of-bounds requested width/height throws instead of Metal SIGABRT.
        let smallDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: 64, height: 8, mipmapped: false
        )
        let smallTex = try XCTUnwrap(device.makeTexture(descriptor: smallDesc))
        XCTAssertThrowsError(try encoder.encodeDirtyFrame(
            texture: smallTex, dirtyRects: [], width: 128, height: 8
        ))

        // 2. Non-bgra8Unorm pixel format throws cleanly.
        let rgbaDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: 64, height: 8, mipmapped: false
        )
        let rgbaTex = try XCTUnwrap(device.makeTexture(descriptor: rgbaDesc))
        XCTAssertThrowsError(try encoder.encodeDirtyFrame(
            texture: rgbaTex, dirtyRects: [], width: 64, height: 8
        ))

        // 3. Private storage mode throws cleanly instead of Metal SIGABRT on getBytes.
        let privateDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: 64, height: 8, mipmapped: false
        )
        privateDesc.storageMode = .private
        let privateTex = try XCTUnwrap(device.makeTexture(descriptor: privateDesc))
        XCTAssertThrowsError(try encoder.encodeDirtyFrame(
            texture: privateTex, dirtyRects: [], width: 64, height: 8
        ))

        // 4. Valid shared texture succeeds and reset() remains safe.
        let groups = try encoder.encodeDirtyFrame(texture: smallTex, dirtyRects: [], width: 64, height: 8)
        XCTAssertEqual(groups.count, 4) // 1 × 256×8 super-tile = 4 × 64×8 strips.
        encoder.reset()
    }

    func testCapturedDisplayFrameDistinguishesZeroDamageFromForceFullFrame() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("This test requires a Metal device.")
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: 64, height: 16, mipmapped: false
        )
        let texture = try XCTUnwrap(device.makeTexture(descriptor: desc))

        // Default init preserves backwards-compatible behavior: empty dirtyRects => forceFullFrame == true.
        let legacyFull = CapturedDisplayFrame(
            texture: texture, width: 64, height: 16, dirtyRects: [], frameNumber: 1, timestampNs: 100
        )
        XCTAssertTrue(legacyFull.forceFullFrame)
        XCTAssertTrue(legacyFull.dirtyRects.isEmpty)

        // Default init with non-empty dirtyRects => forceFullFrame == false.
        let partial = CapturedDisplayFrame(
            texture: texture, width: 64, height: 16,
            dirtyRects: [CGRect(x: 0, y: 0, width: 8, height: 8)], frameNumber: 2, timestampNs: 200
        )
        XCTAssertFalse(partial.forceFullFrame)

        // Explicit zero-damage frame: empty dirtyRects with forceFullFrame == false.
        let zeroDamage = CapturedDisplayFrame(
            texture: texture, width: 64, height: 16,
            dirtyRects: [], frameNumber: 3, timestampNs: 300, forceFullFrame: false
        )
        XCTAssertFalse(zeroDamage.forceFullFrame)
        XCTAssertTrue(zeroDamage.dirtyRects.isEmpty)

        // Explicit full-frame override.
        let forcedFull = CapturedDisplayFrame(
            texture: texture, width: 64, height: 16,
            dirtyRects: [], frameNumber: 4, timestampNs: 400, forceFullFrame: true
        )
        XCTAssertTrue(forcedFull.forceFullFrame)
        XCTAssertTrue(forcedFull.dirtyRects.isEmpty)
    }

    func testParseDirtyRectsParsesCFArrayDictionariesAndDistinguishesNilFromEmpty() {
        // Missing metadata -> nil (caller forces full frame).
        XCTAssertNil(ZeroCopyScreenCapture.parseDirtyRects(from: nil))

        // Unreadable element -> nil (caller forces full frame).
        XCTAssertNil(ZeroCopyScreenCapture.parseDirtyRects(from: ["not-a-rect"] as CFArray))

        // Explicit empty CFArray -> [] (zero-damage frame, NOT nil).
        let emptyCFArray = [] as CFArray
        let parsedEmpty = ZeroCopyScreenCapture.parseDirtyRects(from: emptyCFArray)
        XCTAssertEqual(parsedEmpty, [])

        // CFArray of CFDictionary representations (WindowServer format).
        let r1 = CGRect(x: 16, y: 32, width: 64, height: 48)
        let r2 = CGRect(x: 3376, y: 1424, width: 64, height: 16)
        let cfRects: [CFDictionary] = [r1.dictionaryRepresentation, r2.dictionaryRepresentation]
        let parsedCF = ZeroCopyScreenCapture.parseDirtyRects(from: cfRects as CFArray)
        XCTAssertEqual(parsedCF, [r1, r2])

        // NSValue rect fallback.
        let parsedNSValue = ZeroCopyScreenCapture.parseDirtyRects(from: [NSValue(rect: r1)] as CFArray)
        XCTAssertEqual(parsedNSValue, [r1])
    }

    private func coveredTiles(
        _ groups: [DisplayTileRect], columns: Int, rows: Int, maxWidth: Int, maxHeight: Int
    ) -> Set<Int> {
        var tiles: Set<Int> = []
        for group in groups {
            guard group.x >= 0, group.y >= 0,
                  group.width > 0, group.width <= maxWidth, group.height > 0, group.height <= maxHeight,
                  group.x + group.width <= columns, group.y + group.height <= rows else {
                XCTFail("Out-of-bounds tile group: \(group)")
                continue
            }
            for y in group.y..<(group.y + group.height) {
                for x in group.x..<(group.x + group.width) {
                    XCTAssertTrue(tiles.insert(y * columns + x).inserted, "Repeated tile (\(x), \(y))")
                }
            }
        }
        return tiles
    }

    private func writePixel(_ pixel: [UInt8], in surface: IOSurfaceRef, x: Int, y: Int) throws {
        let status = IOSurfaceLock(surface, [], nil)
        guard status == 0 else { return XCTFail("IOSurfaceLock failed: \(status)") }
        defer { XCTAssertEqual(IOSurfaceUnlock(surface, [], nil), 0) }
        let base = try XCTUnwrap(IOSurfaceGetBaseAddress(surface))
        let address = base.advanced(by: y * IOSurfaceGetBytesPerRow(surface) + x * 4)
        for (offset, byte) in pixel.enumerated() {
            address.storeBytes(of: byte, toByteOffset: offset, as: UInt8.self)
        }
    }

    private func readPixel(_ texture: MTLTexture, x: Int, y: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 4)
        bytes.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            texture.getBytes(base, bytesPerRow: 4, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
        }
        return bytes
    }
}
