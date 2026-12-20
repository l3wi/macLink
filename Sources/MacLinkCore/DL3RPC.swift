import Foundation

/// DL3 TRANS RPC opcodes.
public enum DL3RPCOpcode: UInt16, Equatable, CustomStringConvertible {
    case queryDeviceSummary = 0x0000 // 0-byte payload -> 56B chip/firmware summary
    case queryDeviceCaps = 0x0006    // 0-byte payload -> 24B device capabilities
    case deviceCtrl07 = 0x0007       // [enable 0/1], invoked after setHeadResources
    case setDeviceEnable = 0x000b    // [enable 0/1]
    case getDeviceInfo = 0x000c      // 0-byte payload
    case getOutputStatus = 0x0020    // [outputId] -> 48B output status
    case getEdid = 0x0021            // [outputId] -> raw EDID (>= 128B)
    case setMode = 0x0022            // 52B video mode timing payload
    case bindOutputToHead = 0x0023   // [outputId, headId]
    case getOutputAux = 0x0025       // [outputId]
    case getHeadCaps = 0x0027        // [headId] -> 20B head capabilities
    case setVsyncEvents = 0x0028     // [headId, enable]
    case setOutputHotplug = 0x002a   // [outputId, enable 0/1]
    case setPowerState = 0x002e      // [headId, 0=D0/on, 1=standby, 2=suspend, 3=off]
    case setBlanking = 0x002f        // [headId, 0=unblanked, 1=blanked]
    case queryHeadResources = 0x0030 // 0-byte payload -> 100B resource table
    case setHeadResources = 0x0031   // [headId, 0, param, start, count]
    case setOutputPower = 0x0040     // [outputId, 0=D0/on, 3=D3/off]
    case setCursorImage = 0x0041     // Cursor bitmap upload
    case setCursorConfig = 0x0042    // Cursor dimensions and pixel format
    case setCursorPosition = 0x0043  // Cursor position and visibility
    case setOutputEnable4b = 0x004b  // [outputId, enable 0/1]
    case setOutputEnable4c = 0x004c  // [outputId, enable 0/1]
    case setMonitorEvents = 0x0052   // [headId, enable]
    case getHeadInfo = 0x0053        // [1 << headId] -> >= 8B head info
    case setIfbParam = 0x0055        // [headId, 0, val16]
    case setHeadFlag = 0x0056        // [headId, flag]
    case queryUptime73 = 0x0073      // 0-byte payload -> [u32 uptimeUs, u32 uptimeUs]
    case keepalive = 0x0075          // [timeoutMs_lo, timeoutMs_hi]
    case queryStatus76 = 0x0076      // 0-byte cold-boot status query

    public var description: String {
        String(format: "0x%04x", rawValue)
    }
}

/// 22-byte (`0x16`) DL3 RPC message framing.
///
/// Layout (little-endian):
/// - `[0x00..0x01]` `length` = `totalBytes - 2` (`payload.count + 20`)
/// - `[0x02..0x03]` `opcode` (little-endian uint16)
/// - `[0x04..0x05]` `sequence` (little-endian uint16)
/// - `[0x06..0x15]` 16-byte reserved / metadata block (zeroed on request)
/// - `[0x16..]`     opcode-specific payload
public struct DL3RPCMessage: Equatable {
    public static let headerSize = 22 // 0x16
    static let maxCursorImageChunkSize = 0x7d00

    public var opcode: UInt16
    public var sequence: UInt16
    public var headerExtra: Data { // 16 bytes (0x06..0x15)
        didSet {
            if headerExtra.count != 16 || headerExtra.startIndex != 0 {
                headerExtra = Self.normalizeHeaderExtra(headerExtra)
            }
        }
    }
    public var payload: Data

    private static func normalizeHeaderExtra(_ input: Data) -> Data {
        var extra = Data(count: 16)
        let copyCount = min(16, input.count)
        if copyCount > 0 {
            extra.replaceSubrange(0..<copyCount, with: input.prefix(copyCount))
        }
        return extra
    }

    public init(
        opcode: UInt16,
        sequence: UInt16,
        headerExtra: Data = Data(count: 16),
        payload: Data = Data()
    ) {
        self.opcode = opcode
        self.sequence = sequence
        self.headerExtra = Self.normalizeHeaderExtra(headerExtra)
        self.payload = payload
    }

    public init(opcode: DL3RPCOpcode, sequence: UInt16, payload: Data = Data()) {
        self.init(opcode: opcode.rawValue, sequence: sequence, payload: payload)
    }

    /// RPC reply status code at header offsets `0x14..0x15` (`headerExtra[14..15]`):
    /// `0 = OK`, `0x0b = NOT_SUPPORTED`.
    public var replyStatus: UInt16 {
        guard headerExtra.count >= 16 else { return 0 }
        let base = headerExtra.startIndex
        return UInt16(headerExtra[base + 14]) | (UInt16(headerExtra[base + 15]) << 8)
    }

    public func encode() -> Data {
        let totalSize = Self.headerSize + payload.count
        let wireLength = totalSize - 2
        precondition(
            wireLength <= Int(UInt16.max),
            "DL3RPCMessage exceeds UInt16 wire length limit (65535): got \(wireLength)"
        )
        let lengthField = UInt16(wireLength)
        var data = Data(count: totalSize)
        data[0] = UInt8(lengthField & 0xff)
        data[1] = UInt8((lengthField >> 8) & 0xff)
        data[2] = UInt8(opcode & 0xff)
        data[3] = UInt8((opcode >> 8) & 0xff)
        data[4] = UInt8(sequence & 0xff)
        data[5] = UInt8((sequence >> 8) & 0xff)
        data.replaceSubrange(6..<22, with: headerExtra)
        if !payload.isEmpty {
            data.replaceSubrange(22..<totalSize, with: payload)
        }
        return data
    }

    public static func decode(_ raw: Data) throws -> DL3RPCMessage {
        guard raw.count >= headerSize else {
            throw DL3ProtocolError.rpcMessageTooShort(actual: raw.count)
        }
        let lengthField = Int(raw[raw.startIndex]) | (Int(raw[raw.startIndex + 1]) << 8)
        let expectedTotal = lengthField + 2
        guard lengthField >= headerSize - 2 else {
            throw DL3ProtocolError.rpcMessageTooShort(actual: expectedTotal)
        }
        guard expectedTotal <= raw.count else {
            throw DL3ProtocolError.rpcMessageTooShort(actual: raw.count)
        }
        let opcode = UInt16(raw[raw.startIndex + 2]) | (UInt16(raw[raw.startIndex + 3]) << 8)
        let sequence = UInt16(raw[raw.startIndex + 4]) | (UInt16(raw[raw.startIndex + 5]) << 8)
        let extra = Data(raw[(raw.startIndex + 6)..<(raw.startIndex + 22)])
        let payload = expectedTotal > headerSize
            ? Data(raw[(raw.startIndex + headerSize)..<(raw.startIndex + expectedTotal)])
            : Data()
        return DL3RPCMessage(opcode: opcode, sequence: sequence, headerExtra: extra, payload: payload)
    }

    // MARK: - Typed Request Builders

    public static func getDeviceInfo(seq: UInt16) -> DL3RPCMessage {
        DL3RPCMessage(opcode: .getDeviceInfo, sequence: seq)
    }

    public static func getOutputStatus(outputId: UInt8, seq: UInt16) -> DL3RPCMessage {
        DL3RPCMessage(opcode: .getOutputStatus, sequence: seq, payload: Data([outputId]))
    }

    public static func getEdid(outputId: UInt8, seq: UInt16) -> DL3RPCMessage {
        DL3RPCMessage(opcode: .getEdid, sequence: seq, payload: Data([outputId]))
    }

    public static func getHeadCaps(headId: UInt8, seq: UInt16) -> DL3RPCMessage {
        DL3RPCMessage(opcode: .getHeadCaps, sequence: seq, payload: Data([headId]))
    }

    public static func getHeadInfo(headId: UInt8, seq: UInt16) -> DL3RPCMessage {
        let mask: UInt8 = 1 << (headId & 7)
        return DL3RPCMessage(opcode: .getHeadInfo, sequence: seq, payload: Data([mask]))
    }

    public static func setBlanking(headId: UInt8, enabled: Bool, seq: UInt16) -> DL3RPCMessage {
        DL3RPCMessage(opcode: .setBlanking, sequence: seq, payload: Data([headId, enabled ? 1 : 0]))
    }

    public static func setPowerState(headId: UInt8, state: UInt8, seq: UInt16) -> DL3RPCMessage {
        DL3RPCMessage(opcode: .setPowerState, sequence: seq, payload: Data([headId, state]))
    }

    public static func setDeviceCtrl07(_ enabled: Bool, seq: UInt16) -> DL3RPCMessage {
        DL3RPCMessage(opcode: .deviceCtrl07, sequence: seq, payload: Data([enabled ? 1 : 0]))
    }

    public static func setDeviceEnable(_ enabled: Bool, seq: UInt16) -> DL3RPCMessage {
        DL3RPCMessage(opcode: .setDeviceEnable, sequence: seq, payload: Data([enabled ? 1 : 0]))
    }

    public static func bindOutputToHead(outputId: UInt8, headId: UInt8, seq: UInt16) -> DL3RPCMessage {
        DL3RPCMessage(opcode: .bindOutputToHead, sequence: seq, payload: Data([outputId, headId]))
    }

    public static func setOutputPower(outputId: UInt8, enabled: Bool, seq: UInt16) -> DL3RPCMessage {
        DL3RPCMessage(opcode: .setOutputPower, sequence: seq, payload: Data([outputId, enabled ? 0 : 3]))
    }

    public static func setOutputHotplug(outputId: UInt8, enabled: Bool, seq: UInt16) -> DL3RPCMessage {
        DL3RPCMessage(opcode: .setOutputHotplug, sequence: seq, payload: Data([outputId, enabled ? 1 : 0]))
    }

    public static func setOutputEnable4b(outputId: UInt8, enabled: Bool, seq: UInt16) -> DL3RPCMessage {
        DL3RPCMessage(opcode: .setOutputEnable4b, sequence: seq, payload: Data([outputId, enabled ? 1 : 0]))
    }

    public static func setOutputEnable4c(outputId: UInt8, enabled: Bool, seq: UInt16) -> DL3RPCMessage {
        DL3RPCMessage(opcode: .setOutputEnable4c, sequence: seq, payload: Data([outputId, enabled ? 1 : 0]))
    }

    public static func setVsyncEvents(headId: UInt8, enabled: Bool, seq: UInt16) -> DL3RPCMessage {
        DL3RPCMessage(opcode: .setVsyncEvents, sequence: seq, payload: Data([headId, enabled ? 1 : 0]))
    }

    /// Enable or disable async `0x89` frame-complete/fence events on EP 0x84 (`RPC 0x52`).
    public static func setFrameEvents(headId: UInt8, enabled: Bool, seq: UInt16) -> DL3RPCMessage {
        DL3RPCMessage(opcode: .setMonitorEvents, sequence: seq, payload: Data([headId, enabled ? 1 : 0]))
    }

    /// Upload a chunk from a BGRA cursor bitmap with rows padded to a multiple of 16 bytes.
    public static func setCursorImage(
        headId: UInt8, byteOffset: UInt32, chunk: Data, seq: UInt16
    ) -> DL3RPCMessage {
        precondition(chunk.count <= maxCursorImageChunkSize)
        var payload = Data(capacity: 8 + chunk.count)
        payload.append(contentsOf: [
            UInt8(1) << (headId & 7), 0, 0, 0,
            UInt8(truncatingIfNeeded: byteOffset), UInt8(truncatingIfNeeded: byteOffset >> 8),
            UInt8(truncatingIfNeeded: byteOffset >> 16), UInt8(byteOffset >> 24)
        ])
        payload.append(chunk)
        return DL3RPCMessage(opcode: .setCursorImage, sequence: seq, payload: payload)
    }

    public static func setCursorConfig(
        headId: UInt8, width: UInt16, height: UInt16, format: UInt8, seq: UInt16
    ) -> DL3RPCMessage {
        DL3RPCMessage(opcode: .setCursorConfig, sequence: seq, payload: Data([
            UInt8(1) << (headId & 7), 0,
            UInt8(truncatingIfNeeded: width), UInt8(width >> 8),
            UInt8(truncatingIfNeeded: height), UInt8(height >> 8), format
        ]))
    }

    public static func setCursorPosition(
        headId: UInt8, x: Int16, y: Int16, visible: Bool, seq: UInt16
    ) -> DL3RPCMessage {
        let xBits = UInt16(bitPattern: x)
        let yBits = UInt16(bitPattern: y)
        return DL3RPCMessage(opcode: .setCursorPosition, sequence: seq, payload: Data([
            UInt8(1) << (headId & 7), visible ? 1 : 0,
            UInt8(truncatingIfNeeded: xBits), UInt8(xBits >> 8),
            UInt8(truncatingIfNeeded: yBits), UInt8(yBits >> 8)
        ]))
    }

    /// Hardware watchdog keepalive (`RPC 0x75`), periodically refreshed before `timeoutMs` expires.
    public static func keepalive(timeoutMs: UInt16 = 10_000, seq: UInt16) -> DL3RPCMessage {
        DL3RPCMessage(
            opcode: .keepalive,
            sequence: seq,
            payload: Data([UInt8(timeoutMs & 0xff), UInt8((timeoutMs >> 8) & 0xff)])
        )
    }

    public static func queryUptime73(seq: UInt16) -> DL3RPCMessage {
        DL3RPCMessage(opcode: .queryUptime73, sequence: seq)
    }

    /// Parses the DL-6950 hardware 1 MHz microsecond uptime counter returned by `RPC 0x73`
    /// (`[u32 uptimeUs, u32 uptimeUs]`), wrapping every `2^32 µs` (~71.58 minutes).
    public static func parseUptimeSeconds(fromQuery73Payload payload: Data) -> TimeInterval? {
        guard payload.count >= 4 else { return nil }
        let base = payload.startIndex
        let ticks = UInt32(payload[base])
            | (UInt32(payload[base + 1]) << 8)
            | (UInt32(payload[base + 2]) << 16)
            | (UInt32(payload[base + 3]) << 24)
        return Double(ticks) / 1_000_000.0
    }

    public static func queryStatus76(seq: UInt16) -> DL3RPCMessage {
        DL3RPCMessage(opcode: .queryStatus76, sequence: seq)
    }

    public static func queryHeadResources(seq: UInt16) -> DL3RPCMessage {
        DL3RPCMessage(opcode: .queryHeadResources, sequence: seq)
    }

    /// Allocate hardware head resources (`RPC 0x31`).
    public static func setHeadResources(
        headId: UInt8,
        resourceParam: UInt8,
        start: UInt8,
        count: UInt8,
        seq: UInt16
    ) -> DL3RPCMessage {
        DL3RPCMessage(
            opcode: .setHeadResources,
            sequence: seq,
            payload: Data([headId, 0x00, resourceParam, start, count])
        )
    }

    /// Compute the `(resourceParam, start, count)` allocation tuple from a raw `Query30 (0x30)` reply payload.
    public static func headResourceAllocation(
        fromQuery30Payload payload: Data,
        headId: UInt8,
        headCount: UInt8 = 2,
        shared: Bool = false
    ) -> (resourceParam: UInt8, start: UInt8, count: UInt8)? {
        guard payload.count >= 9, headCount > 0 else { return nil }
        let param = payload[payload.startIndex + 5]
        let total = Int(payload[payload.startIndex + 8])
        if shared {
            return (param, UInt8(truncatingIfNeeded: total * Int(headId)), UInt8(truncatingIfNeeded: total))
        }
        let heads = Int(headCount)
        let perHead = (heads - 1 + total) / heads
        let headIdx = Int(headId)
        let remaining = max(0, total - headIdx * perHead)
        let count = min(remaining, perHead)
        let start = headIdx * perHead
        return (param, UInt8(truncatingIfNeeded: start), UInt8(truncatingIfNeeded: count))
    }

    public static func setMode(_ timing: DL3VideoModeTiming, seq: UInt16) -> DL3RPCMessage {
        DL3RPCMessage(opcode: .setMode, sequence: seq, payload: timing.encodePayload())
    }
}

/// 52-byte (`0x34`) payload for `SetMode` (opcode `0x22`).
///
/// Offsets below are relative to the RPC payload start (which sits at `+0x16` inside the RPC buffer):
/// - `0x00` (`+0x16`): `headId`
/// - `0x01` (`+0x17`): `pixelFormat`
/// - `0x04..0x05` (`+0x1a`): `hActive`
/// - `0x06..0x07` (`+0x1c`): `hBlank` (`hTotal - hActive`)
/// - `0x08..0x09` (`+0x1e`): `hFrontPorch` (`hBorder + hSyncOffset`)
/// - `0x0a..0x0b` (`+0x20`): `hSyncWidth`
/// - `0x0c..0x0d` (`+0x22`): `vActive`
/// - `0x0e..0x0f` (`+0x24`): `vBlank` (`vTotal - vActive`)
/// - `0x10..0x11` (`+0x26`): `vFrontPorch` (`vBorder + vSyncOffset`)
/// - `0x12..0x13` (`+0x28`): `vSyncWidth`
/// - `0x14..0x15` (`+0x2a`): `flags` (bit 8 = hSyncNeg, bit 9 = vSyncNeg, bit 15 = disable)
/// - `0x16..0x17` (`+0x2c`): `refreshRateHz`
/// - `0x18..0x19` (`+0x2e`): `ifbStridePixels` (128-px aligned)
/// - `0x1a..0x1b` (`+0x30`): `ifbHeightLines` (IFB line capacity >= `vActive`)
/// - `0x24..0x27` (`+0x3a`): `0x00ff0080`
/// - `0x28..0x2b` (`+0x3e`): `modeFlags32`
/// - `0x2c` (`+0x42`): `vic`
/// - `0x2d` (`+0x43`): `aspect`
/// - `0x2e` (`+0x44`): `colorSpace`
/// - `0x30..0x33` (`+0x46`): `pixelClock10kHz` (`pixelClockHz / 10_000`, in 10 kHz units)
public struct DL3VideoModeTiming: Equatable {
    public static let payloadSize = 52 // 0x34
    /// DL-6950 (`0x17e9:0x6000`, 128 MB DRAM, 2 heads) fixed IFB byte stride.
    public static let dl6950FixedStrideBytes: UInt16 = 0x4000 // 16,384 bytes
    /// DL-6950 (`0x17e9:0x6000`) IFB height/capacity field.
    public static let dl6950HeightLines: UInt16 = 0x6000 // 24,576
    /// DL-6950 (`0x17e9:0x6000`) `SetMode` pixel format.
    public static let dl6950SetModePixelFormat: UInt8 = 2
    /// DL-6950 (`0x17e9:0x6000`) `SetMode` bits-per-channel value at `+0x2e`.
    public static let dl6950BitsPerChannel: UInt8 = 8
    /// Practical single-head pixel-clock ceiling (~600 MHz DP 1.2 / HDMI 2.0) for DL-6950.
    public static let maxDL6950PixelClockHz: UInt32 = 600_000_000

    public var headId: UInt8
    public var pixelFormat: UInt8
    public var hActive: UInt16
    public var hBlank: UInt16
    public var hSyncEndOffset: UInt16
    public var hSyncWidth: UInt16
    public var vActive: UInt16
    public var vBlank: UInt16
    public var vSyncEndOffset: UInt16
    public var vSyncWidth: UInt16
    public var flags: UInt16
    public var refreshRateHz: UInt16
    public var pixelClockHz: UInt32
    public var ifbStridePixels: UInt16
    public var ifbHeightLines: UInt16
    public var modeFlags32: UInt32
    public var vic: UInt8
    public var aspect: UInt8
    public var colorSpace: UInt8

    public init(
        headId: UInt8 = 0,
        pixelFormat: UInt8 = 1,
        hActive: UInt16,
        hBlank: UInt16,
        hSyncEndOffset: UInt16,
        hSyncWidth: UInt16,
        vActive: UInt16,
        vBlank: UInt16,
        vSyncEndOffset: UInt16,
        vSyncWidth: UInt16,
        flags: UInt16 = 0,
        pixelClockHz: UInt32,
        refreshRateHz: UInt16? = nil,
        ifbStridePixels: UInt16? = nil,
        ifbHeightLines: UInt16? = nil,
        modeFlags32: UInt32 = 0,
        vic: UInt8 = 0,
        aspect: UInt8 = 0,
        colorSpace: UInt8 = 0
    ) {
        self.headId = headId
        self.pixelFormat = pixelFormat
        self.hActive = hActive
        self.hBlank = hBlank
        self.hSyncEndOffset = hSyncEndOffset
        self.hSyncWidth = hSyncWidth
        self.vActive = vActive
        self.vBlank = vBlank
        self.vSyncEndOffset = vSyncEndOffset
        self.vSyncWidth = vSyncWidth
        self.flags = flags
        self.pixelClockHz = pixelClockHz
        let hTot = max(1, Int(hActive) + Int(hBlank))
        let vTot = max(1, Int(vActive) + Int(vBlank))
        let calcHz = Int((Double(pixelClockHz) / Double(hTot * vTot)).rounded())
        self.refreshRateHz = refreshRateHz ?? UInt16(clamping: max(1, calcHz))
        let alignedStride = ((Int(hActive) + 127) / 128) * 128
        self.ifbStridePixels = ifbStridePixels ?? UInt16(clamping: alignedStride)
        self.ifbHeightLines = ifbHeightLines ?? vActive
        self.modeFlags32 = modeFlags32
        self.vic = vic
        self.aspect = aspect
        self.colorSpace = colorSpace
    }

    public static func cvtRB60Hz(headId: UInt8 = 0, width: UInt16, height: UInt16) -> DL3VideoModeTiming {
        let hBlank: UInt16 = 160
        let vBlank = UInt16(max(41, Int((Double(height) * 0.0285).rounded())))
        let pixelClockHz: UInt32
        if width == 3440 && height == 1440 {
            pixelClockHz = 319_750_000 // Preserve the verified ultrawide timing.
        } else {
            let nominalClock = (Int(width) + Int(hBlank)) * (Int(height) + Int(vBlank)) * 60
            let clockStep = 250_000
            pixelClockHz = UInt32(clamping: ((nominalClock + clockStep / 2) / clockStep) * clockStep)
        }
        return DL3VideoModeTiming(
            headId: headId,
            pixelFormat: dl6950SetModePixelFormat,
            hActive: width,
            hBlank: hBlank,
            hSyncEndOffset: 48,
            hSyncWidth: 32,
            vActive: height,
            vBlank: vBlank,
            vSyncEndOffset: 3,
            vSyncWidth: 10,
            flags: 0x0600,
            pixelClockHz: pixelClockHz,
            ifbStridePixels: dl6950FixedStrideBytes,
            ifbHeightLines: dl6950HeightLines,
            colorSpace: dl6950BitsPerChannel
        )
    }

    public func encodePayload() -> Data {
        var out = Data(count: Self.payloadSize)
        func put16(_ off: Int, _ val: UInt16) {
            out[off] = UInt8(val & 0xff)
            out[off + 1] = UInt8((val >> 8) & 0xff)
        }
        func put32(_ off: Int, _ val: UInt32) {
            out[off] = UInt8(val & 0xff)
            out[off + 1] = UInt8((val >> 8) & 0xff)
            out[off + 2] = UInt8((val >> 16) & 0xff)
            out[off + 3] = UInt8((val >> 24) & 0xff)
        }

        out[0x00] = headId
        out[0x01] = pixelFormat
        put16(0x04, hActive)
        put16(0x06, hBlank)
        put16(0x08, hSyncEndOffset)
        put16(0x0a, hSyncWidth)
        put16(0x0c, vActive)
        put16(0x0e, vBlank)
        put16(0x10, vSyncEndOffset)
        put16(0x12, vSyncWidth)
        put16(0x14, flags)
        put16(0x16, refreshRateHz)
        put16(0x18, ifbStridePixels)
        put16(0x1a, ifbHeightLines)
        put32(0x24, 0x00ff_0080) // fixed SetMode header constant
        put32(0x28, modeFlags32)
        out[0x2c] = vic
        out[0x2d] = aspect
        out[0x2e] = colorSpace
        put32(0x30, pixelClockHz / 10_000) // pixel clock in 10 kHz units
        return out
    }
}

/// Decoded DisplayLink vendor functional descriptor (`bDescriptorType = 0x5f`).
/// Example on DL-6950 (`0x17e9:0x6000`): `0c 5f 01 00 0a 00 04 04 01 00 04 00`.
public struct DL3VendorDescriptor: Equatable {
    public struct TLV: Equatable {
        public let tag: UInt8
        public let value: Data
    }

    public let version: UInt16
    public let declaredLength: UInt16
    public let tlvs: [TLV]

    public static func parse(_ raw: Data) -> DL3VendorDescriptor? {
        guard raw.count >= 6, raw[raw.startIndex + 1] == 0x5f else { return nil }
        let version = UInt16(raw[raw.startIndex + 2]) | (UInt16(raw[raw.startIndex + 3]) << 8)
        let declaredLen = UInt16(raw[raw.startIndex + 4]) | (UInt16(raw[raw.startIndex + 5]) << 8)
        var tlvs: [TLV] = []
        var idx = raw.startIndex + 6
        while idx + 2 <= raw.endIndex {
            let tag = raw[idx]
            let len = Int(raw[idx + 1])
            idx += 2
            guard idx + len <= raw.endIndex else { break }
            tlvs.append(TLV(tag: tag, value: Data(raw[idx..<(idx + len)])))
            idx += len
        }
        return DL3VendorDescriptor(version: version, declaredLength: declaredLen, tlvs: tlvs)
    }
}

/// Lightweight EDID 1.3/1.4 summary + multi-DTD timing parser (Block 0 + CEA-861 extensions).
public struct EDIDSummary: Equatable {
    public let manufacturer: String
    public let productCode: UInt16
    public let serialNumber: UInt32
    public let physicalWidthMM: Int?
    public let physicalHeightMM: Int?
    public let monitorName: String?
    public let preferredWidth: Int?
    public let preferredHeight: Int?
    public let preferredRefreshHz: Double?
    public let preferredTiming: DL3VideoModeTiming?
    /// All native-resolution (`preferredWidth × preferredHeight`) DTD timings advertised in EDID
    /// Block 0 and CEA-861 extension blocks, deduplicated by `refreshRateHz` and sorted descending.
    public let nativeTimings: [DL3VideoModeTiming]
    public let extensionBlocks: Int

    /// Returns native-resolution timings within `maxPixelClockHz` and `maxRefreshHz`
    /// (sorted descending by Hz), always ensuring a `60 Hz` entry when within limits
    /// (from EDID if advertised, else CVT-RB 60 Hz).
    public func availableNativeTimings(
        headId: UInt8 = 0,
        maxPixelClockHz: UInt32 = DL3VideoModeTiming.maxDL6950PixelClockHz,
        maxRefreshHz: UInt16? = nil
    ) -> [DL3VideoModeTiming] {
        guard let width = preferredWidth, let height = preferredHeight, width > 0, height > 0 else {
            return []
        }
        var byHz: [UInt16: DL3VideoModeTiming] = [:]
        for var timing in nativeTimings where timing.pixelClockHz <= maxPixelClockHz {
            if let maxRefreshHz, timing.refreshRateHz > maxRefreshHz { continue }
            timing.headId = headId
            if let existing = byHz[timing.refreshRateHz] {
                if timing.pixelClockHz < existing.pixelClockHz {
                    byHz[timing.refreshRateHz] = timing
                }
            } else {
                byHz[timing.refreshRateHz] = timing
            }
        }
        if byHz[60] == nil, (maxRefreshHz.map { 60 <= $0 } ?? true) {
            let fallback60 = DL3VideoModeTiming.cvtRB60Hz(
                headId: headId,
                width: UInt16(clamping: width),
                height: UInt16(clamping: height)
            )
            if fallback60.pixelClockHz <= maxPixelClockHz {
                byHz[60] = fallback60
            }
        }
        return byHz.values.sorted { $0.refreshRateHz > $1.refreshRateHz }
    }

    /// Selects a native-resolution timing for `preferredRefreshHz` (`nil` = Auto).
    /// Auto picks `preferredTiming` when within `maxPixelClockHz` and `maxRefreshHz`,
    /// otherwise the highest supported native EDID timing (or 60 Hz CVT-RB fallback).
    public func selectTiming(
        preferredRefreshHz: UInt16?,
        headId: UInt8 = 0,
        maxPixelClockHz: UInt32 = DL3VideoModeTiming.maxDL6950PixelClockHz,
        maxRefreshHz: UInt16? = nil
    ) -> DL3VideoModeTiming? {
        let available = availableNativeTimings(
            headId: headId,
            maxPixelClockHz: maxPixelClockHz,
            maxRefreshHz: maxRefreshHz
        )
        if let targetHz = preferredRefreshHz, targetHz > 0 {
            let effectiveTarget = maxRefreshHz.map { min(targetHz, $0) } ?? targetHz
            if let exact = available.first(where: { $0.refreshRateHz == effectiveTarget }) {
                return exact
            }
        }
        if var preferred = preferredTiming,
           preferred.pixelClockHz <= maxPixelClockHz,
           (maxRefreshHz.map { preferred.refreshRateHz <= $0 } ?? true) {
            preferred.headId = headId
            return preferred
        }
        return available.first
    }

    private struct ParsedDTD {
        let timing: DL3VideoModeTiming
        let exactRefreshHz: Double?
        let widthMM: Int
        let heightMM: Int
    }

    private static func parseDTD(bytes: [UInt8], offset off: Int) -> ParsedDTD? {
        guard off + 18 <= bytes.count else { return nil }
        let pixClk10k = Int(bytes[off]) | (Int(bytes[off + 1]) << 8)
        guard pixClk10k != 0 else { return nil }
        let syncFlags = bytes[off + 17]
        // Reject interlaced DTDs (bit 7) — DL3 progressive scanout requires full-frame lines.
        guard (syncFlags & 0x80) == 0 else { return nil }
        let hActive = Int(bytes[off + 2]) | ((Int(bytes[off + 4]) & 0xf0) << 4)
        let hBlank = Int(bytes[off + 3]) | ((Int(bytes[off + 4]) & 0x0f) << 8)
        let vActive = Int(bytes[off + 5]) | ((Int(bytes[off + 7]) & 0xf0) << 4)
        let vBlank = Int(bytes[off + 6]) | ((Int(bytes[off + 7]) & 0x0f) << 8)
        guard hActive > 0, vActive > 0, hBlank > 0, vBlank > 0 else { return nil }
        let totalPixels = (hActive + hBlank) * (vActive + vBlank)
        guard totalPixels > 0 else { return nil }
        let exactRefreshHz = Double(pixClk10k * 10_000) / Double(totalPixels)
        // Reject degenerate/corrupted DTDs with impossible refresh rates.
        guard exactRefreshHz.isFinite, exactRefreshHz >= 1.0, exactRefreshHz <= 1000.0 else { return nil }
        let hSyncOff = Int(bytes[off + 8]) | ((Int(bytes[off + 11]) & 0xc0) << 2)
        let hSyncWidth = Int(bytes[off + 9]) | ((Int(bytes[off + 11]) & 0x30) << 4)
        let vSyncOff = (Int(bytes[off + 10]) >> 4) | ((Int(bytes[off + 11]) & 0x0c) << 2)
        let vSyncWidth = (Int(bytes[off + 10]) & 0x0f) | ((Int(bytes[off + 11]) & 0x03) << 4)
        // SetMode timing encoding:
        // - sync polarities are inverted (1 = negative, 0 = positive)
        // - +0x1e/+0x26 take front porch (border + syncOffset), not syncOffset + syncWidth
        var dlFlags: UInt16 = 0
        if (syncFlags & 0x02) == 0 { dlFlags |= 0x0100 } // hSync negative
        if (syncFlags & 0x04) == 0 { dlFlags |= 0x0200 } // vSync negative

        let dtdWMM = Int(bytes[off + 12]) | ((Int(bytes[off + 14]) & 0xf0) << 4)
        let dtdHMM = Int(bytes[off + 13]) | ((Int(bytes[off + 14]) & 0x0f) << 8)

        let timing = DL3VideoModeTiming(
            headId: 0,
            pixelFormat: DL3VideoModeTiming.dl6950SetModePixelFormat,
            hActive: UInt16(clamping: hActive),
            hBlank: UInt16(clamping: hBlank),
            hSyncEndOffset: UInt16(clamping: hSyncOff),
            hSyncWidth: UInt16(clamping: hSyncWidth),
            vActive: UInt16(clamping: vActive),
            vBlank: UInt16(clamping: vBlank),
            vSyncEndOffset: UInt16(clamping: vSyncOff),
            vSyncWidth: UInt16(clamping: vSyncWidth),
            flags: dlFlags | 0x0400,
            pixelClockHz: UInt32(pixClk10k) * 10_000,
            ifbStridePixels: DL3VideoModeTiming.dl6950FixedStrideBytes,
            ifbHeightLines: DL3VideoModeTiming.dl6950HeightLines,
            colorSpace: DL3VideoModeTiming.dl6950BitsPerChannel
        )
        return ParsedDTD(timing: timing, exactRefreshHz: exactRefreshHz, widthMM: dtdWMM, heightMM: dtdHMM)
    }

    public static func parse(_ raw: Data) -> EDIDSummary? {
        let header: [UInt8] = [0x00, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x00]
        guard raw.count >= 128, Array(raw.prefix(8)) == header else { return nil }

        let bytes = [UInt8](raw)
        let mfgWord = (UInt16(bytes[8]) << 8) | UInt16(bytes[9])
        let ch1 = Character(UnicodeScalar(64 + Int((mfgWord >> 10) & 0x1f))!)
        let ch2 = Character(UnicodeScalar(64 + Int((mfgWord >> 5) & 0x1f))!)
        let ch3 = Character(UnicodeScalar(64 + Int(mfgWord & 0x1f))!)
        let mfg = "\(ch1)\(ch2)\(ch3)"
        let product = UInt16(bytes[10]) | (UInt16(bytes[11]) << 8)
        let serial = UInt32(bytes[12])
            | (UInt32(bytes[13]) << 8)
            | (UInt32(bytes[14]) << 16)
            | (UInt32(bytes[15]) << 24)
        var physWMM: Int? = bytes[21] > 0 && bytes[22] > 0 ? Int(bytes[21]) * 10 : nil
        var physHMM: Int? = bytes[21] > 0 && bytes[22] > 0 ? Int(bytes[22]) * 10 : nil

        var name: String?
        var prefW: Int?
        var prefH: Int?
        var prefHz: Double?
        var prefTiming: DL3VideoModeTiming?
        var allParsedDTDs: [ParsedDTD] = []

        for slot in 0..<4 {
            let off = 54 + slot * 18
            let pixClk10k = Int(bytes[off]) | (Int(bytes[off + 1]) << 8)
            if pixClk10k != 0 {
                if let dtd = parseDTD(bytes: bytes, offset: off) {
                    allParsedDTDs.append(dtd)
                    if prefW == nil {
                        prefW = Int(dtd.timing.hActive)
                        prefH = Int(dtd.timing.vActive)
                        prefHz = dtd.exactRefreshHz
                        prefTiming = dtd.timing
                        if dtd.widthMM > 0 && dtd.heightMM > 0 {
                            physWMM = dtd.widthMM
                            physHMM = dtd.heightMM
                        }
                    }
                }
            } else if bytes[off + 2] == 0x00, bytes[off + 3] == 0xfc, bytes[off + 4] == 0x00 {
                let slice = bytes[(off + 5)..<(off + 18)]
                let cleaned = slice.prefix { $0 != 0x0a && $0 != 0x00 }
                name = String(bytes: cleaned, encoding: .ascii)?.trimmingCharacters(in: .whitespaces)
            }
        }

        // Parse additional DTDs from CEA-861 extension blocks (tag 0x02).
        let extCount = Int(bytes[126])
        let availableBlocks = max(0, (bytes.count / 128) - 1)
        for extIdx in 0..<min(extCount, availableBlocks) {
            let blockStart = (extIdx + 1) * 128
            guard bytes[blockStart] == 0x02 else { continue }
            let dtdOffset = Int(bytes[blockStart + 2])
            guard dtdOffset >= 4, dtdOffset <= 127 else { continue }
            var off = blockStart + dtdOffset
            while off + 18 <= blockStart + 127 {
                let pixClk10k = Int(bytes[off]) | (Int(bytes[off + 1]) << 8)
                if pixClk10k == 0 { break }
                if let dtd = parseDTD(bytes: bytes, offset: off) {
                    allParsedDTDs.append(dtd)
                }
                off += 18
            }
        }

        // Fall back to the first valid CEA-861 DTD if Block 0 had no usable DTD.
        if prefW == nil, let first = allParsedDTDs.first {
            prefW = Int(first.timing.hActive)
            prefH = Int(first.timing.vActive)
            prefHz = first.exactRefreshHz
            prefTiming = first.timing
            if first.widthMM > 0 && first.heightMM > 0 {
                physWMM = first.widthMM
                physHMM = first.heightMM
            }
        }

        // Keep the lowest pixel-clock DTD per refresh rate so reduced-blanking variants
        // aren't shadowed by higher-clock standard-blanking DTDs for the same Hz.
        var nativeByHz: [UInt16: DL3VideoModeTiming] = [:]
        if let prefW, let prefH {
            for dtd in allParsedDTDs where Int(dtd.timing.hActive) == prefW && Int(dtd.timing.vActive) == prefH {
                if let existing = nativeByHz[dtd.timing.refreshRateHz] {
                    if dtd.timing.pixelClockHz < existing.pixelClockHz {
                        nativeByHz[dtd.timing.refreshRateHz] = dtd.timing
                    }
                } else {
                    nativeByHz[dtd.timing.refreshRateHz] = dtd.timing
                }
            }
        }
        let nativeTimings = nativeByHz.values.sorted { $0.refreshRateHz > $1.refreshRateHz }

        return EDIDSummary(
            manufacturer: mfg,
            productCode: product,
            serialNumber: serial,
            physicalWidthMM: physWMM,
            physicalHeightMM: physHMM,
            monitorName: name,
            preferredWidth: prefW,
            preferredHeight: prefH,
            preferredRefreshHz: prefHz,
            preferredTiming: prefTiming,
            nativeTimings: nativeTimings,
            extensionBlocks: extCount
        )
    }
}

public extension Data {
    func hexString(limit: Int? = nil) -> String {
        let slice = limit.map { self.prefix($0) } ?? self[...]
        let body = slice.map { String(format: "%02x", $0) }.joined(separator: " ")
        if let limit, self.count > limit {
            return "\(body) ... (\(self.count) bytes total)"
        }
        return body
    }
}
