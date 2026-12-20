import CoreGraphics
import Foundation
import IOSurface
import MacLinkCore
import Metal

private func printUsage() {
    print("""
    maclink — Native macOS DisplayLink DL-6950 driver & protocol tool

    Usage:
      maclink inspect                 Read-only USB descriptor & link inspection (safe while DisplayLink Manager runs)
      maclink probe [options]         Claim DL3 Interface 0, run RESET handshake, and query read-only TRANS RPCs
        --head <N>                    Head index (default: 0)
        --output <N>                  Output index (default: 0)
        --raw                         Print full hex dumps of raw replies
      maclink bench-codec4 [options]  Benchmark zero-copy IOSurface -> Metal Codec 4 Haar+Quant+Huffman encoder
        --width <px>                  Frame width in pixels (default: 3440)
        --height <px>                 Frame height in pixels (default: 1440)
        --frames <N>                  Number of frames to encode (default: 20)
        --lossless                    Use Q=1 lossless quant table instead of balanced
      maclink run [options]           Run native CGVirtualDisplay + ScreenCaptureKit + DL-6950 driver
        --output <N>                  Pin output index (default: auto-detect outputs 0-3)
        --head <N>                    Head index (default: 0)
        --60hz                        Force 60Hz CVT-RB instead of monitor EDID preferred refresh rate
        --hz <N>                      Select a specific EDID refresh rate in Hz (e.g. 60, 85, 100)
        --hidpi | --no-hidpi          Force 2× Retina HiDPI on or off (default: auto from EDID)
        --lossless                    Use lossless 0x03 RawRect instead of the Type-2 codec
        --quant sharp|balanced|fast   Type-2 quantization preset (default: sharp)
        --duration <sec>              Optional run duration before clean shutdown
      maclink test-box [options]      Cold-boot DL-6950 and paint full-screen box or --solid-green via 0x03 RawRect
      maclink test-pattern [options]  Build (and optionally transmit) a DC-only Codec 4 (0x40) color-bar frame
    """)
}

private func runInspect() throws {
    let devices = try inspectDisplayLinkDevices(productID: nil)
    if devices.isEmpty {
        print("No DisplayLink USB devices (VID 0x17e9) detected.")
        return
    }
    for (idx, dev) in devices.enumerated() {
        let speedStr: String
        if let bps = dev.linkSpeedBps {
            speedStr = String(format: "%.1f Gbps (USBSpeed=%d)", Double(bps) / 1e9, dev.usbSpeed ?? -1)
        } else {
            speedStr = "unknown"
        }
        print("[\(idx)] \(dev.vendorName) \(dev.productName)")
        print(String(
            format: "    VID:PID = 0x%04x:0x%04x  bcdDevice = 0x%04x  bcdUSB = 0x%04x  Serial = %@",
            dev.vendorID, dev.productID, dev.bcdDevice, dev.bcdUSB, dev.serialNumber
        ))
        print("    Link    = \(speedStr)  Location = 0x\(String(dev.locationID, radix: 16))")
        print("    Owner   = \(dev.exclusiveOwner ?? "(unclaimed)")")

        for iface in dev.interfaces where iface.interfaceClass == 0xff || iface.interfaceClass == 0xfe {
            print(String(
                format: "    IF #%d alt=%d class=0x%02x sub=0x%02x proto=0x%02x (%d endpoints)",
                iface.interfaceNumber, iface.alternateSetting, iface.interfaceClass,
                iface.interfaceSubClass, iface.interfaceProtocol, iface.endpoints.count
            ))
            if let vraw = iface.vendorDescriptorRaw {
                print("      Vendor 0x5f: \(vraw.hexString())")
                if let vd = iface.vendorDescriptor {
                    let tlvDesc = vd.tlvs.map {
                        String(format: "tag=0x%02x[%@]", $0.tag, $0.value.hexString())
                    }.joined(separator: ", ")
                    print(String(format: "        version=0x%04x len=%d TLVs: %@", vd.version, vd.declaredLength, tlvDesc))
                }
            }
            for ep in iface.endpoints {
                let burst = ep.maxBurst.map { " maxBurst=\($0)" } ?? ""
                print(String(
                    format: "      EP 0x%02x %@ %@ mps=%d%@",
                    ep.address, ep.directionLabel, ep.typeLabel, ep.maxPacketSize, burst
                ))
            }
        }
    }
}

private func runProbe(headId: UInt8, outputId: UInt8, showRaw: Bool) throws {
    print("Opening DisplayLink 0x17e9:0x6000 Interface 0...")
    let transport = try DL3USBTransport(productID: 0x6000)
    defer { transport.close() }

    let videoEps = transport.pipes.videoOut.keys.sorted().map { String(format: "0x%02x", $0) }.joined(separator: ", ")
    print("Opened Interface 0: controlOut(0x02)=pipe \(transport.pipes.controlOut), controlIn(0x84)=pipe \(transport.pipes.controlIn), videoOut=[\(videoEps)]")

    print("\n1) Sending DL3 RESET handshake...")
    let resetReply = try transport.performResetHandshake()
    print("   RESET OK: type=\(resetReply.type) flags=0x\(String(resetReply.flags.rawValue, radix: 16)) extHeaderOffset=\(resetReply.extHeaderOffset)")
    if showRaw {
        print("   raw: \(resetReply.encode().hexString())")
    }

    print("\n2) Opening plaintext DL3 RPC sessions (ch4 OUT -> EP 0x02, ch5 IN -> EP 0x84)...")
    try transport.openControlSessions(outSeq: 0, inSeq: 1)
    print(String(
        format: "   Sessions opened: outSS=0x%02x inSS=0x%02x",
        transport.outSessionByte, transport.inSessionByte
    ))

    var queries: [(String, (UInt16) -> DL3RPCMessage)] = [
        ("FirmwareTrace (0x0c)", { DL3RPCMessage.getDeviceInfo(seq: $0) }),
        ("HeadInfo (0x53, head=\(headId))", { DL3RPCMessage.getHeadInfo(headId: headId, seq: $0) }),
        ("HeadInfo (0x53, head=1)", { DL3RPCMessage.getHeadInfo(headId: 1, seq: $0) }),
        ("DeviceQuery (0x4a, arg=0)", { DL3RPCMessage(opcode: 0x004a, sequence: $0, payload: Data([0])) }),
    ]
    for outIdx in UInt8(0)...UInt8(5) {
        queries.append(("OutputStatus (0x20, out=\(outIdx))", { DL3RPCMessage.getOutputStatus(outputId: outIdx, seq: $0) }))
        queries.append(("EDID (0x21, out=\(outIdx))", { DL3RPCMessage.getEdid(outputId: outIdx, seq: $0) }))
    }

    for (label, builder) in queries {
        print("\n-> Querying \(label)...")
        do {
            let exchange = try transport.sendRPC(builder, timeoutMs: 1500)
            let req = exchange.request
            let pkt = exchange.rawReplyPacket
            print(String(
                format: "   %@ reply: ss=0x%02x pad=%d flags=0x%02x payload=%dB",
                pkt.type.description, pkt.sessionByteValue, pkt.padByteCount,
                pkt.flags.rawValue, pkt.unpaddedPayload.count
            ))
            if let reply = exchange.rpcReply {
                print(String(
                    format: "   RPC: opcode=0x%04x seq=%d (req=%d) status=0x%04x payload=%dB",
                    reply.opcode, reply.sequence, req.sequence, reply.replyStatus, reply.payload.count
                ))
                if req.opcode == DL3RPCOpcode.getEdid.rawValue, let edid = EDIDSummary.parse(reply.payload) {
                    let modeStr: String
                    if let width = edid.preferredWidth, let height = edid.preferredHeight {
                        let refresh = String(format: "%.2f", edid.preferredRefreshHz ?? 0)
                        modeStr = "\(width)x\(height)@\(refresh)Hz"
                    } else {
                        modeStr = "unknown"
                    }
                    print(
                        "   EDID: mfg=\(edid.manufacturer) product=0x\(String(edid.productCode, radix: 16))"
                            + " name=\(edid.monitorName ?? "?") preferred=\(modeStr) extBlocks=\(edid.extensionBlocks)"
                    )
                } else if req.opcode == DL3RPCOpcode.getDeviceInfo.rawValue,
                          let text = String(data: reply.payload, encoding: .utf8) {
                    print("   FirmwareTrace:\n\(text)")
                }
                if (showRaw && reply.payload.count <= 256) || reply.payload.count <= 64 {
                    print("   payload: \(reply.payload.hexString(limit: 128))")
                } else if reply.payload.count > 0 {
                    print("   payload (first 64B): \(reply.payload.hexString(limit: 64))")
                }
            } else {
                print("   raw payload: \(pkt.payload.hexString(limit: showRaw ? nil : 64))")
            }
        } catch {
            print("   ERROR: \(error.localizedDescription)")
        }
    }
}

private final class CLIRunState: @unchecked Sendable {
    private let lock = NSLock()
    private var _interrupted = false
    private var _startDone = false
    private var _startError: Error?
    private var _stopDone = false

    var interrupted: Bool {
        lock.lock(); defer { lock.unlock() }
        return _interrupted
    }

    func markInterrupted() {
        lock.lock()
        _interrupted = true
        lock.unlock()
    }

    var startDone: Bool {
        lock.lock(); defer { lock.unlock() }
        return _startDone
    }

    var startError: Error? {
        lock.lock(); defer { lock.unlock() }
        return _startError
    }

    func completeStart(error: Error? = nil) {
        lock.lock()
        _startError = error
        _startDone = true
        lock.unlock()
    }

    var stopDone: Bool {
        lock.lock(); defer { lock.unlock() }
        return _stopDone
    }

    func markStopDone() {
        lock.lock()
        _stopDone = true
        lock.unlock()
    }
}

private func runDriverLoop(driver: MacLinkNativeDriver, durationSec: Double?) throws {
    let runState = CLIRunState()
    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    let sigQueue = DispatchQueue.global(qos: .userInitiated)
    let sigIntSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: sigQueue)
    let sigTermSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: sigQueue)
    let handleSignal: () -> Void = {
        runState.markInterrupted()
        driver.cancelStart()
    }
    sigIntSrc.setEventHandler(handler: handleSignal)
    sigTermSrc.setEventHandler(handler: handleSignal)
    sigIntSrc.resume()
    sigTermSrc.resume()
    defer {
        sigIntSrc.cancel()
        sigTermSrc.cancel()
    }

    let keepAliveTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in }
    defer { keepAliveTimer.invalidate() }

    Task {
        do {
            let info = try await driver.start()
            print(
                "maclink native driver running: CGVirtualDisplay ID=\(info.displayID) "
                    + "\(info.timing.hActive)x\(info.timing.vActive)@\(info.timing.refreshRateHz)Hz (Ctrl-C to stop)"
            )
            runState.completeStart()
        } catch {
            await driver.stop()
            runState.completeStart(error: error)
        }
    }

    while !runState.startDone {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
    }
    if let startError = runState.startError {
        if runState.interrupted && startError is CancellationError {
            return
        }
        throw startError
    }

    let startNs = DispatchTime.now().uptimeNanoseconds
    var nextStatsNs = startNs + 2_000_000_000
    var runtimeError: Error?
    while !runState.interrupted {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        let nowNs = DispatchTime.now().uptimeNanoseconds
        if let err = driver.lastCaptureError {
            fputs("maclink screen capture stopped: \(err.localizedDescription)\n", stderr)
            runtimeError = err
            break
        }
        if let err = driver.lastTransferError {
            fputs("maclink transfer error: \(err.localizedDescription)\n", stderr)
            runtimeError = err
            break
        }
        if let limit = durationSec, Double(nowNs - startNs) / 1e9 >= limit {
            break
        }
        if nowNs >= nextStatsNs {
            nextStatsNs = nowNs + 2_000_000_000
            let stats = driver.metrics
            print(String(
                format: "  [maclink] sent=%llu dropped=%llu bytes=%llu encode=%.2fms usb=%.2fms fps=%.1f",
                UInt64(max(0, stats.framesSent)),
                UInt64(max(0, stats.framesDropped)),
                UInt64(max(0, stats.bytesSent)),
                stats.lastEncodeMs, stats.lastUSBMs, stats.effectiveFPS
            ))
        }
    }

    Task {
        await driver.stop()
        runState.markStopDone()
    }
    while !runState.stopDone {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
    }
    if let runtimeError {
        throw runtimeError
    }
}

let args = Array(CommandLine.arguments.dropFirst())
let command = args.first ?? "inspect"

do {
    switch command {
    case "inspect":
        try runInspect()
    case "bench-codec4":
        var width = 3440
        var height = 1440
        var frames = 20
        var lossless = false
        var argIdx = 1
        while argIdx < args.count {
            switch args[argIdx] {
            case "--width":
                guard argIdx + 1 < args.count, let parsed = Int(args[argIdx + 1]) else {
                    fputs("maclink bench-codec4: --width requires an integer in 1...16384\n", stderr)
                    exit(2)
                }
                width = parsed
                argIdx += 2
            case "--height":
                guard argIdx + 1 < args.count, let parsed = Int(args[argIdx + 1]) else {
                    fputs("maclink bench-codec4: --height requires an integer in 1...16384\n", stderr)
                    exit(2)
                }
                height = parsed
                argIdx += 2
            case "--frames":
                if argIdx + 1 < args.count, let parsed = Int(args[argIdx + 1]) {
                    frames = max(1, parsed); argIdx += 2
                } else { argIdx += 1 }
            case "--lossless":
                lossless = true; argIdx += 1
            default:
                argIdx += 1
            }
        }
        guard (1...16_384).contains(width), (1...16_384).contains(height) else {
            fputs(
                "maclink bench-codec4: --width and --height must be within 1...16384 (got \(width)x\(height))\n",
                stderr
            )
            exit(2)
        }
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw MacLinkDriverError.metalDeviceUnavailable
        }
        let bytesPerRow = ((width * 4) + 63) & ~63
        let props: [IOSurfacePropertyKey: Any] = [
            .width: width,
            .height: height,
            .bytesPerElement: 4,
            .bytesPerRow: bytesPerRow,
            .allocSize: bytesPerRow * height,
            .pixelFormat: 0x42475241 // 'BGRA'
        ]
        guard let surface = IOSurfaceCreate(props as CFDictionary) else {
            throw VirtualDisplayError.textureCreationFailed
        }
        IOSurfaceLock(surface, [], nil)
        let base = IOSurfaceGetBaseAddress(surface).assumingMemoryBound(to: UInt8.self)
        for rowIdx in 0..<height {
            let row = base.advanced(by: rowIdx * bytesPerRow)
            for colIdx in 0..<width {
                let off = colIdx * 4
                let inWindow = colIdx >= 240 && colIdx < width - 240 && rowIdx >= 140 && rowIdx < height - 140
                if inWindow {
                    let stripe = ((colIdx / 16) ^ (rowIdx / 16)) & 1
                    row[off] = stripe == 0 ? 0xf4 : 0xec
                    row[off + 1] = stripe == 0 ? 0xf6 : 0xee
                    row[off + 2] = stripe == 0 ? 0xf8 : 0xf0
                } else {
                    row[off] = UInt8((colIdx * 255) / max(1, width))
                    row[off + 1] = UInt8((rowIdx * 255) / max(1, height))
                    row[off + 2] = 0x24
                }
                row[off + 3] = 0xff
            }
        }
        IOSurfaceUnlock(surface, [], nil)
        let texture = try ZeroCopyTextureWrapper.wrapIOSurface(surface, device: device)
        let quant = lossless ? Codec4QuantTable.lossless : Codec4QuantTable.balanced
        let encoder = try MetalCodec4Encoder(device: device, quantTable: quant)
        let warmup = try encoder.encodeDirtyFrame(texture: texture, dirtyRects: [], width: width, height: height)
        let startNs = DispatchTime.now().uptimeNanoseconds
        var lastBytes = 0
        var lastGroups = 0
        for _ in 0..<frames {
            let groups = try encoder.encodeDirtyFrame(texture: texture, dirtyRects: [], width: width, height: height)
            lastGroups = groups.count
            lastBytes = groups.reduce(0) { $0 + $1.payload.count }
        }
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0
        let avgMs = elapsedMs / Double(frames)
        let rawBytes = width * height * 4
        let ratio = Double(rawBytes) / Double(max(1, lastBytes))
        print(String(
            format: "Metal Codec 4 (%@, zero-copy IOSurface -> MTLStorageModeShared): %dx%d x %d frames (warmup=%d groups)",
            lossless ? "lossless Q=1" : "balanced", width, height, frames, warmup.count
        ))
        print(String(
            format: "  Avg encode: %.2f ms/frame (%.1f FPS) | Output: %d groups, %d bytes (%.2fx vs %dB raw BGRA)",
            avgMs, 1000.0 / max(0.001, avgMs), lastGroups, lastBytes, ratio, rawBytes
        ))
    case "run":
        var outputId: UInt8 = 0
        var autoDetectOutput = true
        var headId: UInt8 = 0
        var force60Hz = false
        var targetRefreshHz: UInt16?
        var hiDPI: Bool?
        var lossless = false
        var quantTable: Codec4QuantTable = .dl6950Sharp
        var durationSec: Double?
        var argIdx = 1
        while argIdx < args.count {
            switch args[argIdx] {
            case "--output":
                guard argIdx + 1 < args.count, let parsed = UInt8(args[argIdx + 1]), parsed <= 3 else {
                    fputs("maclink run: --output requires an integer in 0...3\n", stderr)
                    exit(2)
                }
                outputId = parsed
                autoDetectOutput = false
                argIdx += 2
            case "--head":
                guard argIdx + 1 < args.count, let parsed = UInt8(args[argIdx + 1]), parsed <= 1 else {
                    fputs("maclink run: --head requires an integer in 0...1\n", stderr)
                    exit(2)
                }
                headId = parsed
                argIdx += 2
            case "--60hz":
                force60Hz = true
                targetRefreshHz = 60
                argIdx += 1
            case "--native-hz":
                force60Hz = false
                targetRefreshHz = nil
                argIdx += 1
            case "--hz":
                guard argIdx + 1 < args.count, let parsed = UInt16(args[argIdx + 1]), parsed > 0 else {
                    fputs("maclink run: --hz requires a positive integer refresh rate\n", stderr)
                    exit(2)
                }
                targetRefreshHz = parsed
                force60Hz = (parsed == 60)
                argIdx += 2
            case "--hidpi":
                hiDPI = true; argIdx += 1
            case "--no-hidpi":
                hiDPI = false; argIdx += 1
            case "--lossless":
                lossless = true; argIdx += 1
            case "--quant":
                let preset = argIdx + 1 < args.count ? args[argIdx + 1] : ""
                switch preset {
                case "sharp": quantTable = .dl6950Sharp
                case "balanced": quantTable = .balanced
                case "fast": quantTable = .fast
                default:
                    fputs("maclink run: --quant requires sharp, balanced, or fast\n", stderr)
                    exit(2)
                }
                argIdx += 2
            case "--duration":
                guard argIdx + 1 < args.count,
                      let parsed = Double(args[argIdx + 1]),
                      parsed.isFinite, parsed > 0 else {
                    fputs("maclink run: --duration requires a finite positive number of seconds\n", stderr)
                    exit(2)
                }
                durationSec = parsed
                argIdx += 2
            default:
                argIdx += 1
            }
        }
        let driver = try MacLinkNativeDriver(options: .init(
            outputId: outputId,
            autoDetectOutput: autoDetectOutput,
            headId: headId,
            force60Hz: force60Hz,
            targetRefreshHz: targetRefreshHz,
            hiDPI: hiDPI,
            quantTable: quantTable,
            useType2Codec: !lossless
        ))
        try runDriverLoop(driver: driver, durationSec: durationSec)
    case "probe-rpcs":
        let transport = try DL3USBTransport(productID: 0x6000)
        defer { transport.close() }
        let reset = try transport.performResetHandshake()
        print("RESET OK (ext=\(reset.extHeaderOffset))")
        try transport.openControlSessions(outSeq: 0, inSeq: 1)

        func callRaw(_ label: String, opcode: UInt16, payload: [UInt8]) throws {
            let res = try transport.sendRPC({ seq in
                DL3RPCMessage(opcode: opcode, sequence: seq, payload: Data(payload))
            }, timeoutMs: 2000)
            if let rep = res.rpcReply {
                let hex = rep.payload.prefix(48).map { String(format: "%02x", $0) }.joined(separator: " ")
                print(String(
                    format: "  %-28s -> status=0x%04x len=%3d [%@]",
                    (label as NSString).utf8String!, rep.replyStatus, rep.payload.count, hex
                ))
            } else {
                print("  \(label) -> NO REPLY")
            }
        }

        try callRaw("0x00 DeviceInfo([])", opcode: 0x00, payload: [])
        try callRaw("0x06 DeviceCaps([])", opcode: 0x06, payload: [])
        try callRaw("0x30 Query30([])", opcode: 0x30, payload: [])
        try callRaw("0x73 Query73([])", opcode: 0x73, payload: [])
        try callRaw("0x76 Query76([])", opcode: 0x76, payload: [])
        try callRaw("0x0b DeviceEnable([1])", opcode: 0x0b, payload: [1])
        try callRaw("0x40 OutputPower([0, 0=D0])", opcode: 0x40, payload: [0, 0])
        try callRaw("0x2a OutputInit([0, 1])", opcode: 0x2a, payload: [0, 1])
        try callRaw("0x4c Output4c([0, 1])", opcode: 0x4c, payload: [0, 1])
        try callRaw("0x4b Output4b([0, 1])", opcode: 0x4b, payload: [0, 1])
        try callRaw("0x20 OutputStatus([0])", opcode: 0x20, payload: [0])
        try callRaw("0x21 ReadEDID([0])", opcode: 0x21, payload: [0])
        try callRaw("0x23 BindOut([0, 0])", opcode: 0x23, payload: [0, 0])
        try callRaw("0x23 BindOut([0, 0xff])", opcode: 0x23, payload: [0, 0xff])
        try callRaw("0x2e PowerState([0, 0])", opcode: 0x2e, payload: [0, 0])
        try callRaw("0x2e PowerState([0, 1])", opcode: 0x2e, payload: [0, 1])
        try callRaw("0x2e PowerState([0, 2])", opcode: 0x2e, payload: [0, 2])
        try callRaw("0x23 BindOut([0, 0]) post2e", opcode: 0x23, payload: [0, 0])
        try callRaw("0x53 HeadInfo([1])", opcode: 0x53, payload: [1])
        try callRaw("0x52 Head52([0, 1])", opcode: 0x52, payload: [0, 1])
        try callRaw("0x56 Head56([0, 1])", opcode: 0x56, payload: [0, 1])
        try callRaw("0x23 BindOut([0, 0]) post52", opcode: 0x23, payload: [0, 0])
    case "test-box":
        var holdSeconds = 6
        var headId: UInt8 = 0
        var outputId: UInt8 = 0
        var channelId: UInt8 = 0
        var fbAddress: UInt32 = 0
        var fbBank: UInt8 = 0
        var force60Hz = false
        var solidGreen = false
        var argIndex = 1
        while argIndex < args.count {
            switch args[argIndex] {
            case "--hold" where argIndex + 1 < args.count:
                holdSeconds = max(1, Int(args[argIndex + 1]) ?? 6)
                argIndex += 2
            case "--head" where argIndex + 1 < args.count:
                headId = UInt8(args[argIndex + 1]) ?? 0
                argIndex += 2
            case "--output" where argIndex + 1 < args.count:
                outputId = UInt8(args[argIndex + 1]) ?? 0
                argIndex += 2
            case "--channel" where argIndex + 1 < args.count:
                channelId = UInt8(args[argIndex + 1]) ?? 0
                argIndex += 2
            case "--fb-addr" where argIndex + 1 < args.count:
                let rawStr = args[argIndex + 1].replacingOccurrences(of: "0x", with: "")
                fbAddress = UInt32(rawStr, radix: 16) ?? 0
                argIndex += 2
            case "--fb-bank" where argIndex + 1 < args.count:
                fbBank = UInt8(args[argIndex + 1]) ?? 0
                argIndex += 2
            case "--60hz":
                force60Hz = true
                argIndex += 1
            case "--solid-green":
                solidGreen = true
                argIndex += 1
            default:
                argIndex += 1
            }
        }
        let transport = try DL3USBTransport(productID: 0x6000)
        defer { transport.close() }
        let reset = try transport.performResetHandshake()
        print("1) RESET OK (ext=\(reset.extHeaderOffset))")
        try transport.openControlSessions(outSeq: 0, inSeq: 1)
        try transport.sendInitialMap()

        func logBoxRPC(_ label: String, _ builder: (UInt16) -> DL3RPCMessage) throws -> DL3RPCMessage? {
            let res = try transport.sendRPC(builder, timeoutMs: 5000)
            if let reply = res.rpcReply {
                print(String(
                    format: "   %@ -> status=0x%04x payload=%dB",
                    label, reply.replyStatus, reply.payload.count
                ))
                return reply
            }
            return nil
        }

        print("2) Bringing up DL-6950 head \(headId) / output \(outputId) & reading live EDID...")
        if let q30 = try logBoxRPC("Query30(0x30)", { DL3RPCMessage.queryHeadResources(seq: $0) }),
           let alloc = DL3RPCMessage.headResourceAllocation(fromQuery30Payload: q30.payload, headId: headId, shared: true) {
            _ = try logBoxRPC("SetHeadResources(0x31)") {
                DL3RPCMessage.setHeadResources(
                    headId: headId, resourceParam: alloc.resourceParam,
                    start: alloc.start, count: alloc.count, seq: $0
                )
            }
        }
        _ = try logBoxRPC("DeviceEnable(0x0b, 1)") { DL3RPCMessage.setDeviceEnable(true, seq: $0) }
        _ = try logBoxRPC("SetOutputPower(0x40, D0=ON)") {
            DL3RPCMessage.setOutputPower(outputId: outputId, enabled: true, seq: $0)
        }
        _ = try logBoxRPC("SetOutputHotplug(0x2a, 1)") {
            DL3RPCMessage.setOutputHotplug(outputId: outputId, enabled: true, seq: $0)
        }
        _ = try logBoxRPC("SetOutputEnable4c(0x4c, 1)") {
            DL3RPCMessage.setOutputEnable4c(outputId: outputId, enabled: true, seq: $0)
        }
        _ = try logBoxRPC("SetOutputEnable4b(0x4b, 1)") {
            DL3RPCMessage.setOutputEnable4b(outputId: outputId, enabled: true, seq: $0)
        }
        usleep(150_000)
        _ = try logBoxRPC("OutputStatus(0x20)") { DL3RPCMessage.getOutputStatus(outputId: outputId, seq: $0) }
        var timing = DL3VideoModeTiming(
            headId: headId,
            pixelFormat: DL3VideoModeTiming.dl6950SetModePixelFormat,
            hActive: 3440,
            hBlank: 160,
            hSyncEndOffset: 48,
            hSyncWidth: 32,
            vActive: 1440,
            vBlank: 41,
            vSyncEndOffset: 3,
            vSyncWidth: 10,
            flags: 0x0600,
            pixelClockHz: 319_750_000,
            ifbStridePixels: DL3VideoModeTiming.dl6950FixedStrideBytes,
            ifbHeightLines: DL3VideoModeTiming.dl6950HeightLines,
            colorSpace: DL3VideoModeTiming.dl6950BitsPerChannel
        )
        let edidReply = try logBoxRPC("GetEDID(0x21)") { DL3RPCMessage.getEdid(outputId: outputId, seq: $0) }
        if let edidReply, let parsed = EDIDSummary.parse(edidReply.payload) {
            print("   Live EDID: \(parsed)")
            if !force60Hz, let liveTiming = parsed.preferredTiming {
                timing = liveTiming
                timing.headId = headId
                print("   Using monitor's exact preferred DTD: \(timing.hActive)x\(timing.vActive) pclk=\(timing.pixelClockHz)Hz")
            } else if force60Hz {
                print("   Using safe 60Hz CVT-RB timing: \(timing.hActive)x\(timing.vActive)@60Hz pclk=\(timing.pixelClockHz)Hz")
            }
        }

        print("3) Binding output \(outputId) -> head \(headId), setting mode, D0 active, unblanking...")
        _ = try logBoxRPC("BindOutputToHead(0x23, out=\(outputId), head=\(headId))") {
            DL3RPCMessage.bindOutputToHead(outputId: outputId, headId: headId, seq: $0)
        }
        _ = try logBoxRPC("SetMode(0x22, \(timing.hActive)x\(timing.vActive))") {
            DL3RPCMessage.setMode(timing, seq: $0)
        }
        _ = try logBoxRPC("SetVsyncEvents(0x28, 1)") {
            DL3RPCMessage.setVsyncEvents(headId: headId, enabled: true, seq: $0)
        }
        _ = try logBoxRPC("SetPowerState(0x2e, 0=D0/ON)") {
            DL3RPCMessage.setPowerState(headId: headId, state: 0, seq: $0)
        }
        _ = try logBoxRPC("SetBlanking(0x2f, 0=unblanked)") {
            DL3RPCMessage.setBlanking(headId: headId, enabled: false, seq: $0)
        }

        let epHex = String(format: "0x%02x", DL3USBTransport.videoEndpointAddress(forChannel: channelId) ?? 0)
        print(String(
            format: "4) Opening video ch %u (EP %@) fb=0x%08x bank=%u & painting full-screen pattern...",
            channelId, epHex, fbAddress, fbBank
        ))
        // Open DL-6950 video channel 0x00 with initial session epoch 1
        let baseCh = channelId & 0x0f
        try transport.openVideoChannel(channelId: baseCh, sessionSeq: 2, epoch: 1, sessionFlags: 0x0000)
        let screenW = Int(timing.hActive)
        let screenH = Int(timing.vActive)
        let refFb: UInt32 = (fbAddress == 0) ? 0x0200_0000 : 0x0000_0000
        let refBank: UInt8 = (fbBank == 0) ? 1 : 0
        let fullFrame = DL3TestPatternBuilder.buildRawBox(
            screenWidth: screenW,
            screenHeight: screenH,
            boxWidth: 1000,
            boxHeight: 600,
            borderWidth: 40,
            clearBackground: true,
            solidGreen: solidGreen,
            fbAddress: fbAddress,
            fbBank: fbBank,
            refFbAddress: refFb,
            refFbBank: refBank,
            frameId: 1
        )
        let sentFull = try transport.sendRoutedVideoBlocks(fullFrame.blocks, baseChannel: baseCh)
        print("   Full frame painted: \(fullFrame.tileGroupCount) raw 0x03 rects (\(sentFull) bytes)")
        print("   Holding steady on screen for \(holdSeconds) seconds (with MAP keepalive)...")
        for _ in 0..<holdSeconds {
            sleep(1)
            try? transport.sendInitialMap()
        }
        let trace = try logBoxRPC("FirmwareTrace(0x0c)") { DL3RPCMessage.getDeviceInfo(seq: $0) }
        if let trace, let text = String(data: trace.payload, encoding: .utf8), !text.isEmpty {
            print("   FirmwareTrace:\n\(text)")
        }
    case "test-pattern":
        var width = 640
        var height = 480
        var headId: UInt8 = 0
        var outputId: UInt8 = 0
        var dryRun = false
        var argIndex = 1
        while argIndex < args.count {
            switch args[argIndex] {
            case "--width" where argIndex + 1 < args.count:
                width = Int(args[argIndex + 1]) ?? 640
                argIndex += 2
            case "--height" where argIndex + 1 < args.count:
                height = Int(args[argIndex + 1]) ?? 480
                argIndex += 2
            case "--head" where argIndex + 1 < args.count:
                headId = UInt8(args[argIndex + 1]) ?? 0
                argIndex += 2
            case "--output" where argIndex + 1 < args.count:
                outputId = UInt8(args[argIndex + 1]) ?? 0
                argIndex += 2
            case "--dry-run":
                dryRun = true
                argIndex += 1
            default:
                argIndex += 1
            }
        }
        let built = DL3TestPatternBuilder.buildColorBars(widthPixels: width, heightPixels: height)
        print(
            "Built Codec 4 (0x40) color-bar test frame: \(width)x\(height)"
                + " -> \(built.tileGroupCount) tile groups, \(built.blocks.count) blocks,"
                + " \(built.totalPayloadBytes) bytes"
        )
        if dryRun {
            if let firstStore = built.blocks.first(where: { $0.opcode == .storeBlock }) {
                print("Sample StoreBlock (0x80): \(firstStore.encode().hexString(limit: 48))")
            }
        } else {
            let transport = try DL3USBTransport(productID: 0x6000)
            defer { transport.close() }
            let reset = try transport.performResetHandshake()
            print("1) RESET OK (ext=\(reset.extHeaderOffset))")
            try transport.openControlSessions(outSeq: 0, inSeq: 1)

            func logRPC(_ label: String, _ builder: (UInt16) -> DL3RPCMessage) throws -> DL3RPCMessage? {
                let res = try transport.sendRPC(builder, timeoutMs: 2000)
                if let reply = res.rpcReply {
                    print(String(
                        format: "   %@ -> status=0x%04x payload=%dB [%@]",
                        label, reply.replyStatus, reply.payload.count, reply.payload.hexString(limit: 24)
                    ))
                    return reply
                }
                print("   \(label) -> raw \(res.rawReplyPacket.type) \(res.rawReplyPacket.payload.count)B")
                return nil
            }

            print("2) Powering output \(outputId) & querying live EDID...")
            _ = try logRPC("SetOutputPower(0x40, on)") {
                DL3RPCMessage.setOutputPower(outputId: outputId, enabled: true, seq: $0)
            }
            usleep(350_000)
            _ = try logRPC("OutputStatus(0x20)") { DL3RPCMessage.getOutputStatus(outputId: outputId, seq: $0) }
            let edidReply = try logRPC("GetEDID(0x21)") { DL3RPCMessage.getEdid(outputId: outputId, seq: $0) }
            var activeTiming: DL3VideoModeTiming?
            if let reply = edidReply, let edid = EDIDSummary.parse(reply.payload) {
                let mode = "\(edid.preferredWidth ?? 0)x\(edid.preferredHeight ?? 0)@"
                    + String(format: "%.2fHz", edid.preferredRefreshHz ?? 0)
                print("   Parsed EDID: \(edid.manufacturer) '\(edid.monitorName ?? "?")' preferred=\(mode)")
                activeTiming = edid.preferredTiming
            }

            print("3) Binding output \(outputId) -> head \(headId) & setting mode...")
            _ = try logRPC("BindOutputToHead(0x23)") {
                DL3RPCMessage.bindOutputToHead(outputId: outputId, headId: headId, seq: $0)
            }
            _ = try logRPC("HeadCaps(0x27)") { DL3RPCMessage.getHeadCaps(headId: headId, seq: $0) }
            let modeTiming = activeTiming ?? DL3VideoModeTiming(
                headId: headId,
                pixelFormat: 1,
                hActive: 3440,
                hBlank: 160,
                hSyncEndOffset: 80,
                hSyncWidth: 32,
                vActive: 1440,
                vBlank: 77,
                vSyncEndOffset: 13,
                vSyncWidth: 10,
                flags: 0x0100,
                pixelClockHz: 546_000_000
            )
            var headTiming = modeTiming
            headTiming.headId = headId
            _ = try logRPC("SetMode(0x22, \(headTiming.hActive)x\(headTiming.vActive))") {
                DL3RPCMessage.setMode(headTiming, seq: $0)
            }
            _ = try logRPC("SetPowerState(0x2e, 1)") {
                DL3RPCMessage.setPowerState(headId: headId, state: 1, seq: $0)
            }
            _ = try logRPC("SetBlanking(0x2f, off)") {
                DL3RPCMessage.setBlanking(headId: headId, enabled: false, seq: $0)
            }

            let finalFrame = DL3TestPatternBuilder.buildColorBars(
                widthPixels: Int(headTiming.hActive),
                heightPixels: Int(headTiming.vActive)
            )
            print("4) Opening ch 0 (EP 0x08) & transmitting \(finalFrame.tileGroupCount) Codec 4 (0x40) tile groups...")
            try transport.openVideoChannel(channelId: 0, sessionSeq: 2)
            let sent = try transport.sendVideoBlocks(finalFrame.blocks, channelId: 0)
            print("   Transmitted \(sent) framed bytes on ch 0 (EP 0x08).")

            usleep(200_000)
            let trace = try logRPC("FirmwareTrace(0x0c)") { DL3RPCMessage.getDeviceInfo(seq: $0) }
            if let trace, let text = String(data: trace.payload, encoding: .utf8), !text.isEmpty {
                print("   FirmwareTrace:\n\(text)")
            }
            print("5) Holding 2 seconds on screen before exiting...")
            sleep(2)
        }
    case "check-warm":
        let transport = try DL3USBTransport(productID: 0x6000)
        defer { transport.close() }
        _ = try transport.performResetHandshake()
        try transport.openControlSessions(outSeq: 0, inSeq: 1)
        try transport.sendInitialMap()

        if let q73 = try? transport.sendRPC({ DL3RPCMessage.queryUptime73(seq: $0) }, timeoutMs: 1000).rpcReply,
           let uptime = DL3RPCMessage.parseUptimeSeconds(fromQuery73Payload: q73.payload) {
            print(String(format: "  Serial=%@  Query73 uptime before probe: %.2fs", transport.serialNumber, uptime))
        }

        let t0 = DispatchTime.now().uptimeNanoseconds
        let isWarm = try transport.probeVideoPipeWarm(timeoutMs: 60)
        let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
        print(String(format: "  RESULT: %@ (%.2f ms)", isWarm ? "WARM" : "COLD", ms))

        if let q73After = try? transport.sendRPC({ DL3RPCMessage.queryUptime73(seq: $0) }, timeoutMs: 1000).rpcReply,
           let uptime = DL3RPCMessage.parseUptimeSeconds(fromQuery73Payload: q73After.payload) {
            print(String(format: "  Query73 uptime after probe:  %.2fs — dock alive, no reboot!", uptime))
        } else {
            print("  Query73 after probe: FAILED (dock reset USB)")
        }
    case "probe":
        var headId: UInt8 = 0
        var outputId: UInt8 = 0
        var showRaw = false
        var argIndex = 1
        while argIndex < args.count {
            switch args[argIndex] {
            case "--head" where argIndex + 1 < args.count:
                headId = UInt8(args[argIndex + 1]) ?? 0
                argIndex += 2
            case "--output" where argIndex + 1 < args.count:
                outputId = UInt8(args[argIndex + 1]) ?? 0
                argIndex += 2
            case "--raw":
                showRaw = true
                argIndex += 1
            default:
                argIndex += 1
            }
        }
        try runProbe(headId: headId, outputId: outputId, showRaw: showRaw)
    case "-h", "--help", "help":
        printUsage()
    default:
        printUsage()
        exit(2)
    }
} catch {
    fputs("maclink error: \(error.localizedDescription)\n", stderr)
    exit(1)
}
