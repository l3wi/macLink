import Foundation

/// DL3 transport packet types (low nibble of header byte 4).
public enum DL3PacketType: UInt8, Equatable, CustomStringConvertible {
    case nop = 0
    case reset = 1
    case trans = 2
    case map = 3
    case data = 4

    public var description: String {
        switch self {
        case .nop: return "NOP"
        case .reset: return "RESET"
        case .trans: return "TRANS"
        case .map: return "MAP"
        case .data: return "DATA"
        }
    }
}

/// DL3 transport header flags (header byte 5):
/// 0x80=header, 0x40=block, 0x20=reset, 0x10=end.
public struct DL3PacketFlags: OptionSet, Equatable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let end = DL3PacketFlags(rawValue: 0x10)      // 'e'
    public static let reset = DL3PacketFlags(rawValue: 0x20)    // 'r'
    public static let block = DL3PacketFlags(rawValue: 0x40)    // 'b'
    public static let header = DL3PacketFlags(rawValue: 0x80)   // 'h'
}

/// DL3 wire transport frame (16-byte base header + optional extended header + payload).
///
/// Layout (little-endian):
/// - `[0..1]`  prefix / reserved (`0x0000`)
/// - `[2..3]`  `length` = `12 + extHeaderOffset + payload.count` (`totalWireBytes - 4`)
/// - `[4]`     packet type (low nibble) | upper nibble metadata
/// - `[5]`     flags (`0x80=header, 0x40=block, 0x20=reset, 0x10=end`)
/// - `[6..10]` channel / block / sequence fields
/// - `[11]`    `extHeaderOffset` (extra header bytes before payload)
/// - `[12..15]` header tail / reserved
/// - `[16 + extHeaderOffset ..]` payload
public struct DL3Packet: Equatable {
    public static let baseHeaderSize = 16
    public static let lengthHeaderBias = 12 // `length` field excludes the first 4 bytes

    public var type: DL3PacketType
    public var typeHighNibble: UInt8
    public var flags: DL3PacketFlags
    public var meta: Data { // 5 bytes (offsets 6..10)
        didSet {
            if meta.count != 5 || meta.startIndex != 0 {
                meta = Self.normalizeMeta(meta)
            }
        }
    }
    public var extHeaderOffset: UInt8
    public var tail: UInt32 // bytes 12..15
    public var extHeader: Data
    public var payload: Data

    private static func normalizeMeta(_ input: Data) -> Data {
        var normalized = Data(count: 5)
        let copyLen = min(5, input.count)
        if copyLen > 0 {
            normalized.replaceSubrange(0..<copyLen, with: input.prefix(copyLen))
        }
        return normalized
    }

    public init(
        type: DL3PacketType,
        typeHighNibble: UInt8 = 0,
        flags: DL3PacketFlags = [],
        meta: Data = Data(count: 5),
        extHeaderOffset: UInt8 = 0,
        tail: UInt32 = 0,
        extHeader: Data = Data(),
        payload: Data = Data()
    ) {
        self.type = type
        self.typeHighNibble = typeHighNibble & 0x0f
        self.flags = flags
        self.meta = Self.normalizeMeta(meta)
        self.extHeaderOffset = extHeaderOffset
        self.tail = tail
        self.extHeader = extHeader
        self.payload = payload
    }

    /// 16-byte DL3 link reset packet: len=12, type=RESET(1), flags=0x10 (end).
    public static func resetHandshake() -> DL3Packet {
        DL3Packet(type: .reset, flags: [.end])
    }

    /// 16-byte channel reset packet: len=12, type=RESET(1), flags=0x00.
    public static func channelReset() -> DL3Packet {
        DL3Packet(type: .reset, flags: [])
    }

    /// Initial 144-byte DL3 MAP packet: len=0x8c (12 + 128), type=MAP(3), 128-byte zeroed slot map.
    public static func initialMap() -> DL3Packet {
        DL3Packet(type: .map, payload: Data(count: 128))
    }

    /// Pack session ID byte (`sessionSeq < 32 | (epoch < 8) << 5`).
    public static func sessionByte(sessionSeq: UInt8, epoch: UInt8) -> UInt8 {
        (sessionSeq & 0x1f) | ((epoch & 0x07) << 5)
    }

    /// 32-byte DL3 TRANS session-open packet for an OUT channel (e.g. `0x04` -> EP 0x02, `0x00`/`0x10` -> EP 0x08).
    public static func openOutSession(
        channelId: UInt8,
        sessionSeq: UInt8,
        epoch: UInt8 = 1,
        sessionFlags: UInt16 = 0
    ) -> DL3Packet {
        var body = Data(count: 16)
        body[0] = channelId // byte 16 on wire (full channelId, e.g. 0x00 or 0x10 on EP 0x08)
        body[2] = UInt8(sessionFlags & 0xff)        // byte 18 on wire (session flags low byte)
        body[3] = UInt8((sessionFlags >> 8) & 0xff) // byte 19 on wire (session flags high byte)
        let meta = Data([0, 0, sessionByte(sessionSeq: sessionSeq, epoch: epoch), 0, 0])
        return DL3Packet(type: .trans, flags: [], meta: meta, payload: body)
    }

    /// 32-byte DL3 TRANS session-open packet for an IN channel
    /// (e.g. channel 5 -> EP 0x84; plaintext: byte[16]=channelId, u16[18..19]=0x0008).
    public static func openInSession(channelId: UInt8, sessionSeq: UInt8, epoch: UInt8 = 1) -> DL3Packet {
        var body = Data(count: 16)
        body[0] = channelId // byte 16 on wire
        body[2] = 0x08      // byte 18 on wire: (flags=0) | 0x08
        body[3] = 0x00
        let meta = Data([0, 0, sessionByte(sessionSeq: sessionSeq, epoch: epoch), 0, 0])
        return DL3Packet(type: .trans, flags: [], meta: meta, payload: body)
    }

    /// Outgoing 16-byte-padded DL3 RPC DATA frame:
    /// - `[2..3]` = `paddedLen + 12`
    /// - `[4..7]` = `0x00000004` (`type = DATA (4)`)
    /// - `[8]`    = `sessionByte`
    /// - `[10]`   = `padBytes` (`paddedLen - payload.count`)
    /// - `[16..]` = `payload` zero-padded to a 16-byte multiple
    public static func rpcDataOut(payload: Data, sessionByte: UInt8) -> DL3Packet {
        let paddedLen = (payload.count + 15) & ~15
        let padBytes = paddedLen - payload.count
        var padded = Data(count: paddedLen)
        if !payload.isEmpty {
            padded.replaceSubrange(0..<payload.count, with: payload)
        }
        let meta = Data([0, 0, sessionByte, 0, UInt8(padBytes)])
        return DL3Packet(type: .data, flags: [], meta: meta, payload: padded)
    }

    /// Stamps a 16-byte-padded DL3 `DATA` frame directly into `destination` (which must have capacity
    /// for at least `16 + ((payload.count + 15) & ~15)` bytes) with zero heap allocations.
    /// Returns the total wire byte count written.
    @discardableResult
    public static func writeDataOut(
        payload: Data,
        sessionByte: UInt8,
        into destination: UnsafeMutableRawPointer
    ) -> Int {
        let payloadCount = payload.count
        let paddedLen = (payloadCount + 15) & ~15
        let padBytes = paddedLen - payloadCount
        let declaredLen = Self.lengthHeaderBias + paddedLen
        precondition(
            declaredLen <= Int(UInt16.max),
            "DL3Packet declared length exceeds UInt16.max (65535): got \(declaredLen)"
        )

        memset(destination, 0, Self.baseHeaderSize)
        destination.storeBytes(of: UInt8(declaredLen & 0xff), toByteOffset: 2, as: UInt8.self)
        destination.storeBytes(of: UInt8((declaredLen >> 8) & 0xff), toByteOffset: 3, as: UInt8.self)
        destination.storeBytes(of: DL3PacketType.data.rawValue, toByteOffset: 4, as: UInt8.self)
        destination.storeBytes(of: sessionByte, toByteOffset: 8, as: UInt8.self)
        destination.storeBytes(of: UInt8(padBytes), toByteOffset: 10, as: UInt8.self)

        if payloadCount > 0 {
            payload.withUnsafeBytes { src in
                if let base = src.baseAddress {
                    destination.advanced(by: Self.baseHeaderSize).copyMemory(from: base, byteCount: payloadCount)
                }
            }
        }
        if padBytes > 0 {
            memset(destination.advanced(by: Self.baseHeaderSize + payloadCount), 0, padBytes)
        }
        return Self.baseHeaderSize + paddedLen
    }

    /// Wrap a TRANS payload directly.
    public static func transaction(
        payload: Data,
        flags: DL3PacketFlags = [.end],
        extHeaderOffset: UInt8 = 0
    ) -> DL3Packet {
        let ext = extHeaderOffset > 0 ? Data(count: Int(extHeaderOffset)) : Data()
        return DL3Packet(
            type: .trans,
            flags: flags,
            extHeaderOffset: extHeaderOffset,
            extHeader: ext,
            payload: payload
        )
    }

    /// Header byte `[8]` (sessionSeq | epoch << 5).
    public var sessionByteValue: UInt8 { meta[2] }

    /// Header byte `[10]` (trailing pad byte count on RPC DATA frames).
    public var padByteCount: UInt8 { meta[4] }

    /// Unpadded payload slice for incoming DL3 RPC DATA frames.
    public var unpaddedPayload: Data {
        let pad = Int(padByteCount)
        guard pad > 0, pad <= payload.count else { return payload }
        return payload.prefix(payload.count - pad)
    }

    /// Total encoded wire length of this packet in bytes (`16 + extLen + payload.count`).
    public var wireByteCount: Int {
        Self.baseHeaderSize + max(Int(extHeaderOffset), extHeader.count) + payload.count
    }

    public func encode() -> Data {
        let extLen = max(Int(extHeaderOffset), extHeader.count)
        precondition(extLen <= Int(UInt8.max), "DL3Packet extHeader exceeds 255 bytes: got \(extLen)")
        let declaredLen = Self.lengthHeaderBias + extLen + payload.count
        precondition(
            declaredLen <= Int(UInt16.max),
            "DL3Packet declared length exceeds UInt16.max (65535): got \(declaredLen)"
        )
        var data = Data(count: Self.baseHeaderSize + extLen + payload.count)
        data[0] = 0
        data[1] = 0
        data[2] = UInt8(declaredLen & 0xff)
        data[3] = UInt8((declaredLen >> 8) & 0xff)
        data[4] = ((typeHighNibble & 0x0f) << 4) | (type.rawValue & 0x0f)
        data[5] = flags.rawValue
        data.replaceSubrange(6..<11, with: meta)
        data[11] = UInt8(extLen & 0xff)
        data[12] = UInt8(tail & 0xff)
        data[13] = UInt8((tail >> 8) & 0xff)
        data[14] = UInt8((tail >> 16) & 0xff)
        data[15] = UInt8((tail >> 24) & 0xff)
        if !extHeader.isEmpty {
            data.replaceSubrange(Self.baseHeaderSize..<(Self.baseHeaderSize + extHeader.count), with: extHeader)
        }
        if !payload.isEmpty {
            let start = Self.baseHeaderSize + extLen
            data.replaceSubrange(start..<(start + payload.count), with: payload)
        }
        return data
    }

    public static func decode(_ raw: Data) throws -> DL3Packet {
        guard raw.count >= baseHeaderSize else {
            throw DL3ProtocolError.packetTooShort(expectedAtLeast: baseHeaderSize, actual: raw.count)
        }
        let declaredLen = Int(raw[raw.startIndex + 2]) | (Int(raw[raw.startIndex + 3]) << 8)
        let typeByte = raw[raw.startIndex + 4]
        guard let pktType = DL3PacketType(rawValue: typeByte & 0x0f) else {
            throw DL3ProtocolError.unknownPacketType(typeByte & 0x0f)
        }
        let flags = DL3PacketFlags(rawValue: raw[raw.startIndex + 5])
        let extOffset = Int(raw[raw.startIndex + 11])
        let payloadStart = baseHeaderSize + extOffset
        guard payloadStart <= raw.count else {
            throw DL3ProtocolError.invalidExtHeaderOffset(extOffset, packetSize: raw.count)
        }
        let minDeclaredLen = lengthHeaderBias + extOffset
        guard declaredLen >= minDeclaredLen else {
            throw DL3ProtocolError.packetTooShort(expectedAtLeast: payloadStart, actual: declaredLen + 4)
        }
        let expectedTotal = declaredLen + 4
        guard expectedTotal <= raw.count else {
            throw DL3ProtocolError.packetTooShort(expectedAtLeast: expectedTotal, actual: raw.count)
        }
        let payloadEnd = expectedTotal
        let tail = UInt32(raw[raw.startIndex + 12])
            | (UInt32(raw[raw.startIndex + 13]) << 8)
            | (UInt32(raw[raw.startIndex + 14]) << 16)
            | (UInt32(raw[raw.startIndex + 15]) << 24)

        let extData = extOffset > 0
            ? raw[(raw.startIndex + baseHeaderSize)..<(raw.startIndex + payloadStart)]
            : Data()
        let payload = payloadEnd > payloadStart
            ? raw[(raw.startIndex + payloadStart)..<(raw.startIndex + payloadEnd)]
            : Data()

        return DL3Packet(
            type: pktType,
            typeHighNibble: (typeByte >> 4) & 0x0f,
            flags: flags,
            meta: Data(raw[(raw.startIndex + 6)..<(raw.startIndex + 11)]),
            extHeaderOffset: UInt8(extOffset),
            tail: tail,
            extHeader: Data(extData),
            payload: Data(payload)
        )
    }
}

public enum DL3ProtocolError: Error, LocalizedError, Equatable {
    case packetTooShort(expectedAtLeast: Int, actual: Int)
    case unknownPacketType(UInt8)
    case invalidExtHeaderOffset(Int, packetSize: Int)
    case rpcMessageTooShort(actual: Int)
    case rpcSequenceMismatch(expected: UInt16, actual: UInt16)
    case resetTimeout

    public var errorDescription: String? {
        switch self {
        case let .packetTooShort(exp, act):
            return "DL3 packet too short: expected at least \(exp) bytes, got \(act)"
        case let .unknownPacketType(packetType):
            return String(format: "Unknown DL3 packet type: 0x%02x", packetType)
        case let .invalidExtHeaderOffset(off, size):
            return "Invalid DL3 extHeaderOffset \(off) for packet of size \(size)"
        case let .rpcMessageTooShort(act):
            return "DL3 RPC message too short: expected >= 22 bytes, got \(act)"
        case let .rpcSequenceMismatch(exp, act):
            return "DL3 RPC sequence mismatch: expected \(exp), got \(act)"
        case .resetTimeout:
            return "Timed out waiting for echoed DL3 RESET packet"
        }
    }
}
