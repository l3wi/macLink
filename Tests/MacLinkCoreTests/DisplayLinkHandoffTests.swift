import CoreGraphics
import Foundation
import IOKit
import Metal
import XCTest
@testable import MacLinkCore

final class DisplayLinkHandoffTests: XCTestCase {
    func testColdDockTransferErrorDetection() {
        let aborted = MacLinkUSBError.iokitFailure(
            operation: "WritePipeAsyncTO(EP 0x08) at blk#22/9723 op=0x03 len=2080B ch=0x00 session=0x22 sent=45760B",
            code: kIOReturnAborted
        )
        let timedOut = MacLinkUSBError.iokitFailure(
            operation: "WritePipeTO(EP 0x08)",
            code: kIOReturnTimeout
        )
        let usbTimeout = MacLinkUSBError.iokitFailure(
            operation: "WritePipeAsyncTO(EP 0x08)",
            code: Int32(bitPattern: 0xe000_4051)
        )
        let stalled = MacLinkUSBError.iokitFailure(
            operation: "WritePipeAsyncTO(EP 0x08)",
            code: Int32(bitPattern: 0xe000_404f)
        )

        // Frame 1 (framesSent == 0) EP 0x08 stall/abort/timeout = cold dock
        XCTAssertTrue(DisplayLinkHandoffPolicy.isColdDockTransferError(aborted, framesSent: 0))
        XCTAssertTrue(DisplayLinkHandoffPolicy.isColdDockTransferError(timedOut, framesSent: 0))
        XCTAssertTrue(DisplayLinkHandoffPolicy.isColdDockTransferError(usbTimeout, framesSent: 0))
        XCTAssertTrue(DisplayLinkHandoffPolicy.isColdDockTransferError(stalled, framesSent: 0))

        // Once frames have streamed, the dock is already warm — do not misclassify as cold
        XCTAssertFalse(DisplayLinkHandoffPolicy.isColdDockTransferError(aborted, framesSent: 1))
        XCTAssertFalse(DisplayLinkHandoffPolicy.isColdDockTransferError(timedOut, framesSent: 42))

        // Unrelated endpoints / errors must not trigger cold handoff
        let ctrlError = MacLinkUSBError.iokitFailure(operation: "WritePipeTO(EP 0x02)", code: kIOReturnAborted)
        let noDevice = MacLinkUSBError.iokitFailure(operation: "WritePipeAsyncTO(EP 0x08)", code: kIOReturnNoDevice)
        let busy = MacLinkUSBError.exclusiveAccessHeld(owner: "pid 123, DisplayLinkUserAgent")
        XCTAssertFalse(DisplayLinkHandoffPolicy.isColdDockTransferError(ctrlError, framesSent: 0))
        XCTAssertFalse(DisplayLinkHandoffPolicy.isColdDockTransferError(noDevice, framesSent: 0))
        XCTAssertFalse(DisplayLinkHandoffPolicy.isColdDockTransferError(busy, framesSent: 0))
    }

    func testDisplayLinkOwnerMatching() {
        XCTAssertTrue(DisplayLinkHandoffPolicy.isDisplayLinkOwner("pid 2510, DisplayLinkUserAgent"))
        XCTAssertTrue(DisplayLinkHandoffPolicy.isDisplayLinkOwner("DisplayLink Manager"))
        XCTAssertFalse(DisplayLinkHandoffPolicy.isDisplayLinkOwner(nil))
        XCTAssertFalse(DisplayLinkHandoffPolicy.isDisplayLinkOwner(""))
        XCTAssertFalse(DisplayLinkHandoffPolicy.isDisplayLinkOwner("pid 999, OtherUSBApp"))
    }

    func testWarmWaitRemainingRecognizesAlreadyWarmDisplayLink() {
        let now = Date(timeIntervalSince1970: 1_000_000)

        // DisplayLink running 10s, dock already attached at app launch -> already warm (0s wait)
        let warmPreAttached = DisplayLinkHandoffPolicy.warmWaitRemaining(
            displayLinkLaunchedAt: now.addingTimeInterval(-10),
            dockConnectedAt: nil,
            now: now
        )
        XCTAssertEqual(warmPreAttached, 0, accuracy: 0.001)

        // DisplayLink running 10s, dock attached 6s ago -> already warm (0s wait)
        let warmBothOld = DisplayLinkHandoffPolicy.warmWaitRemaining(
            displayLinkLaunchedAt: now.addingTimeInterval(-10),
            dockConnectedAt: now.addingTimeInterval(-6),
            now: now
        )
        XCTAssertEqual(warmBothOld, 0, accuracy: 0.001)

        // DisplayLink running 10s, dock JUST plugged in 1.2s ago -> wait remaining 2.8s
        let freshDock = DisplayLinkHandoffPolicy.warmWaitRemaining(
            displayLinkLaunchedAt: now.addingTimeInterval(-10),
            dockConnectedAt: now.addingTimeInterval(-1.2),
            now: now
        )
        XCTAssertEqual(freshDock, 2.8, accuracy: 0.001)

        // DisplayLink launched 0.5s ago, dock attached 20s ago -> wait remaining 3.5s
        let freshApp = DisplayLinkHandoffPolicy.warmWaitRemaining(
            displayLinkLaunchedAt: now.addingTimeInterval(-0.5),
            dockConnectedAt: now.addingTimeInterval(-20),
            now: now
        )
        XCTAssertEqual(freshApp, 3.5, accuracy: 0.001)

        // Both timestamps unknown -> conservative full 4.0s wait
        let unknownBoth = DisplayLinkHandoffPolicy.warmWaitRemaining(
            displayLinkLaunchedAt: nil,
            dockConnectedAt: nil,
            now: now
        )
        XCTAssertEqual(unknownBoth, 4.0, accuracy: 0.001)
    }

    func testHandoffGatePreventsInfiniteLoopsAndResetsOnReconnectOrManualStart() {
        var gate = DisplayLinkHandoffGate(autoHandoffEnabled: true)

        // One-shot cold handoff per attachment
        XCTAssertTrue(gate.consumeColdHandoffAttempt())
        XCTAssertFalse(gate.consumeColdHandoffAttempt())

        // Busy handoff is tracked independently so an early busy takeover still allows one cold fallback
        XCTAssertTrue(gate.consumeBusyHandoffAttempt())
        XCTAssertFalse(gate.consumeBusyHandoffAttempt())

        // Streaming cleanly proves the dock is warm: disables cold handoff, clears busy breaker
        gate.markStreamingActive()
        XCTAssertFalse(gate.consumeColdHandoffAttempt())
        XCTAssertTrue(gate.consumeBusyHandoffAttempt())

        // Reconnect / wake resets everything cleanly
        gate.resetForReconnectOrWake()
        XCTAssertTrue(gate.consumeColdHandoffAttempt())

        // Manual start resets everything cleanly
        gate.resetForManualStart()
        XCTAssertTrue(gate.consumeColdHandoffAttempt())

        // Disabling auto-handoff blocks both automatic paths
        gate.resetForManualStart()
        gate.autoHandoffEnabled = false
        XCTAssertFalse(gate.consumeColdHandoffAttempt())
        XCTAssertFalse(gate.consumeBusyHandoffAttempt())
    }

    func testTransferQueueFiresOnErrorCallbackImmediately() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device available")
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: 64,
            height: 64,
            mipmapped: false
        )
        desc.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: desc) else {
            XCTFail("Failed to create test texture")
            return
        }

        final class FailingSink: DL3VideoSink {
            func sendControlRPC(
                _ builder: (UInt16) -> DL3RPCMessage,
                timeoutMs: UInt32
            ) throws -> DL3USBTransport.RPCExchangeResult {
                throw MacLinkUSBError.iokitFailure(operation: "sendRPC", code: kIOReturnTimeout)
            }
            func openVideoChannel(channelId: UInt8, sessionSeq: UInt8, epoch: UInt8) throws {}
            func sendRoutedVideoBlocks(_ blocks: [DL3DataBlock], baseChannel: UInt8, timeoutMs: UInt32) throws -> Int {
                throw MacLinkUSBError.iokitFailure(operation: "WritePipeAsyncTO(EP 0x08)", code: kIOReturnAborted)
            }
        }
        final class DummyEncoder: DL3FrameEncoderProtocol {
            func buildInitBlocks(width: UInt16, height: UInt16, strideBytes: UInt16) -> [DL3DataBlock] { [] }
            func encodeDirtyFrame(
                texture: MTLTexture,
                dirtyRects: [CGRect],
                width: Int,
                height: Int
            ) throws -> [PipelineTileGroup] {
                [
                    PipelineTileGroup(
                        tileX: 0,
                        tileY: 0,
                        widthTiles: 8,
                        heightTiles: 8,
                        payload: Data([0x40, 0x00, 0x00, 0x00])
                    )
                ]
            }
        }

        let expectation = expectation(description: "onError called immediately on EP 0x08 failure")
        var receivedError: Error?
        let queue = DL3AsyncTransferQueue(
            sink: FailingSink(),
            encoder: DummyEncoder(),
            onError: { err in
                receivedError = err
                expectation.fulfill()
            }
        )

        XCTAssertTrue(queue.enqueueFrame(texture: texture, dirtyRects: [], width: 64, height: 64))
        wait(for: [expectation], timeout: 2.0)
        queue.stop()

        XCTAssertNotNil(receivedError)
        XCTAssertTrue(
            DisplayLinkHandoffPolicy.isColdDockTransferError(receivedError!, framesSent: queue.metrics.framesSent)
        )
    }

    func testQuery73UptimeParsing() {
        // 0x013ea6dd = 20_883_165 us = 20.883165s (observed live on DL-6950)
        let payload = Data([0xdd, 0xa6, 0x3e, 0x01, 0xdd, 0xa6, 0x3e, 0x01])
        let uptime = DL3RPCMessage.parseUptimeSeconds(fromQuery73Payload: payload)
        XCTAssertNotNil(uptime)
        XCTAssertEqual(uptime ?? 0, 20.883165, accuracy: 0.000001)

        // Short payload returns nil
        XCTAssertNil(DL3RPCMessage.parseUptimeSeconds(fromQuery73Payload: Data([0x01, 0x02, 0x03])))
        XCTAssertNil(DL3RPCMessage.parseUptimeSeconds(fromQuery73Payload: Data()))
    }

    func testBootEpochComparisonHandles32BitWraparoundAndPowerCycle() {
        let baseEpoch: TimeInterval = 1_766_230_000.0
        let period = DisplayLinkBootEpochPolicy.uptimeCounterPeriodSeconds

        // Same boot session (small jitter)
        XCTAssertTrue(
            DisplayLinkBootEpochPolicy.isSameBootSession(bootEpochA: baseEpoch, bootEpochB: baseEpoch + 0.4)
        )
        XCTAssertTrue(
            DisplayLinkBootEpochPolicy.isSameBootSession(bootEpochA: baseEpoch, bootEpochB: baseEpoch - 2.5)
        )

        // Same boot session after 1x and 3x 71.58-minute 32-bit microsecond wraps
        XCTAssertTrue(
            DisplayLinkBootEpochPolicy.isSameBootSession(
                bootEpochA: baseEpoch + period + 0.2,
                bootEpochB: baseEpoch
            )
        )
        XCTAssertTrue(
            DisplayLinkBootEpochPolicy.isSameBootSession(
                bootEpochA: baseEpoch + 3.0 * period - 0.8,
                bootEpochB: baseEpoch
            )
        )

        // Different boot session (dock power-cycled 35s later)
        XCTAssertFalse(
            DisplayLinkBootEpochPolicy.isSameBootSession(bootEpochA: baseEpoch + 35.0, bootEpochB: baseEpoch)
        )
    }

    func testBootEpochComparisonRespectsMaxAgeSeconds() {
        let baseEpoch: TimeInterval = 1_766_230_000.0
        let period = DisplayLinkBootEpochPolicy.uptimeCounterPeriodSeconds

        // Within default 12h max age: 1x (~1.19h) and 3x (~3.58h) wraps match
        XCTAssertTrue(
            DisplayLinkBootEpochPolicy.isSameBootSession(
                bootEpochA: baseEpoch + period,
                bootEpochB: baseEpoch
            )
        )
        XCTAssertTrue(
            DisplayLinkBootEpochPolicy.isSameBootSession(
                bootEpochA: baseEpoch + 3.0 * period,
                bootEpochB: baseEpoch
            )
        )

        // > 12h apart (11x wrap = ~13.12h): rejected even though perfectly aligned modulo 71.58m
        let staleOffset = 11.0 * period
        XCTAssertGreaterThan(staleOffset, DisplayLinkBootEpochPolicy.defaultMaxBootEpochAgeSeconds)
        XCTAssertFalse(
            DisplayLinkBootEpochPolicy.isSameBootSession(
                bootEpochA: baseEpoch + staleOffset,
                bootEpochB: baseEpoch
            )
        )
        XCTAssertFalse(
            DisplayLinkBootEpochPolicy.isSameBootSession(
                bootEpochA: baseEpoch - staleOffset,
                bootEpochB: baseEpoch
            )
        )

        // Disabling maxAgeSeconds (nil) allows unbounded wrap comparison
        XCTAssertTrue(
            DisplayLinkBootEpochPolicy.isSameBootSession(
                bootEpochA: baseEpoch + staleOffset,
                bootEpochB: baseEpoch,
                maxAgeSeconds: nil
            )
        )

        // Custom maxAgeSeconds (e.g. 1 hour) rejects a 1x wrap (~71.58m)
        XCTAssertFalse(
            DisplayLinkBootEpochPolicy.isSameBootSession(
                bootEpochA: baseEpoch + period,
                bootEpochB: baseEpoch,
                maxAgeSeconds: 3600
            )
        )
    }

    func testFreshColdBootPolicyRespectsHotplugAndWraparound() {
        let savedEpoch: TimeInterval = 1_766_230_000.0
        let period = DisplayLinkBootEpochPolicy.uptimeCounterPeriodSeconds

        // Newly hotplugged dock with 4s uptime and new boot epoch -> fresh cold boot (skip EP 0x08 write!)
        XCTAssertTrue(
            DisplayLinkBootEpochPolicy.isFreshColdBoot(
                uptimeSeconds: 4.2,
                bootEpoch: savedEpoch + 120.0,
                savedWarmBootEpoch: savedEpoch,
                recentlyHotplugged: true
            )
        )

        // Newly hotplugged dock with 4s uptime that matches saved warm boot across 32-bit wrap -> NOT cold!
        XCTAssertFalse(
            DisplayLinkBootEpochPolicy.isFreshColdBoot(
                uptimeSeconds: 4.2,
                bootEpoch: savedEpoch + period + 0.1,
                savedWarmBootEpoch: savedEpoch,
                recentlyHotplugged: true
            )
        )

        // App launch (not recently hotplugged) -> NOT assumed cold; let 3ms EP 0x08 probe decide
        XCTAssertFalse(
            DisplayLinkBootEpochPolicy.isFreshColdBoot(
                uptimeSeconds: 4.2,
                bootEpoch: savedEpoch + 120.0,
                savedWarmBootEpoch: savedEpoch,
                recentlyHotplugged: false
            )
        )

        // Long-running dock (> 15s uptime) -> NOT assumed cold; let 3ms EP 0x08 probe decide
        XCTAssertFalse(
            DisplayLinkBootEpochPolicy.isFreshColdBoot(
                uptimeSeconds: 45.0,
                bootEpoch: savedEpoch + 120.0,
                savedWarmBootEpoch: savedEpoch,
                recentlyHotplugged: true
            )
        )
    }
}
