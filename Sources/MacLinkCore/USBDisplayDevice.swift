import Foundation
import IOKit
import IOKit.usb

public enum MacLinkUSBError: Error, LocalizedError {
    case deviceNotFound(vendorID: UInt16, productID: UInt16?)
    case exclusiveAccessHeld(owner: String?)
    case interfaceNotFound(interfaceNumber: UInt8)
    case missingEndpoint(address: UInt8)
    case iokitFailure(operation: String, code: kern_return_t)

    public var errorDescription: String? {
        switch self {
        case let .deviceNotFound(vid, pid):
            if let pid {
                return String(format: "DisplayLink USB device 0x%04x:0x%04x not found", vid, pid)
            }
            return String(format: "No DisplayLink USB device (VID 0x%04x) found", vid)
        case let .exclusiveAccessHeld(owner):
            if let owner {
                return "USB Interface 0 is exclusively owned by '\(owner)'. Quit DisplayLink Manager before running `maclink probe`."
            }
            return "USB Interface 0 is exclusively owned by another process. Quit DisplayLink Manager before running `maclink probe`."
        case let .interfaceNotFound(num):
            return "USB Interface #\(num) not found on device"
        case let .missingEndpoint(addr):
            return String(format: "Required USB endpoint 0x%02x not found on Interface 0", addr)
        case let .iokitFailure(op, code):
            return String(format: "IOKit %@ failed (0x%08x)", op, UInt32(bitPattern: code))
        }
    }
}

public struct USBEndpointInfo: Equatable {
    public let address: UInt8
    public let transferType: UInt8 // 0=ctrl, 1=isoc, 2=bulk, 3=intr
    public let maxPacketSize: UInt16
    public let interval: UInt8
    public let maxBurst: UInt8?

    public var isIn: Bool { (address & 0x80) != 0 }
    public var directionLabel: String { isIn ? "IN " : "OUT" }
    public var typeLabel: String {
        switch transferType & 0x03 {
        case 0: return "CTRL"
        case 1: return "ISOC"
        case 2: return "BULK"
        case 3: return "INTR"
        default: return "?"
        }
    }
}

public struct USBInterfaceDescriptorInfo: Equatable {
    public let interfaceNumber: UInt8
    public let alternateSetting: UInt8
    public let interfaceClass: UInt8
    public let interfaceSubClass: UInt8
    public let interfaceProtocol: UInt8
    public let endpoints: [USBEndpointInfo]
    public let vendorDescriptorRaw: Data?

    public var vendorDescriptor: DL3VendorDescriptor? {
        vendorDescriptorRaw.flatMap { DL3VendorDescriptor.parse($0) }
    }
}

public struct DisplayLinkDeviceSnapshot {
    public let vendorID: UInt16
    public let productID: UInt16
    public let bcdDevice: UInt16
    public let bcdUSB: UInt16
    public let productName: String
    public let vendorName: String
    public let serialNumber: String
    public let locationID: UInt32
    public let linkSpeedBps: UInt64?
    public let usbSpeed: Int?
    public let exclusiveOwner: String?
    public let interfaces: [USBInterfaceDescriptorInfo]
}

// MARK: - IOKit UUID Constants

private let kDisplayLinkVendorID: UInt16 = 0x17e9
private let kUSBTransactionTimeout: kern_return_t = Int32(bitPattern: 0xe000_4051)
private let kUSBPipeStalled: kern_return_t = Int32(bitPattern: 0xe000_404f)

private let uuidUSBDeviceUserClient = CFUUIDGetConstantUUIDWithBytes(
    nil,
    0x9d, 0xc7, 0xb7, 0x80, 0x9e, 0xc0, 0x11, 0xd4,
    0xa5, 0x4f, 0x00, 0x0a, 0x27, 0x05, 0x28, 0x61
)!

private let uuidUSBInterfaceUserClient = CFUUIDGetConstantUUIDWithBytes(
    nil,
    0x2d, 0x97, 0x86, 0xc6, 0x9e, 0xf3, 0x11, 0xd4,
    0xad, 0x51, 0x00, 0x0a, 0x27, 0x05, 0x28, 0x61
)!

private let uuidIOCFPlugIn = CFUUIDGetConstantUUIDWithBytes(
    nil,
    0xc2, 0x44, 0xe8, 0x58, 0x10, 0x9c, 0x11, 0xd4,
    0x91, 0xd4, 0x00, 0x50, 0xe4, 0xc6, 0x42, 0x6f
)!

private let uuidUSBDeviceInterface650 = CFUUIDGetConstantUUIDWithBytes(
    nil,
    0x4a, 0xac, 0x1b, 0x2e, 0x24, 0xc2, 0x47, 0x6a,
    0x96, 0x4d, 0x91, 0x33, 0x35, 0x34, 0xf2, 0xcc
)!

private let uuidUSBInterfaceInterface700 = CFUUIDGetConstantUUIDWithBytes(
    nil,
    0x17, 0xf9, 0xe5, 0x9c, 0xb0, 0xa1, 0x40, 0x1d,
    0x9a, 0xc0, 0x8d, 0xe2, 0x7a, 0xc6, 0x04, 0x7e
)!

private func registryProperty(_ service: io_service_t, key: String) -> Any? {
    IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
}

private func findDisplayLinkServices(productID: UInt16? = nil) throws -> [io_service_t] {
    guard let matching: NSMutableDictionary = IOServiceMatching("IOUSBHostDevice") else {
        throw MacLinkUSBError.iokitFailure(operation: "IOServiceMatching", code: kIOReturnError)
    }

    var iter: io_iterator_t = 0
    let kr = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter)
    guard kr == KERN_SUCCESS else {
        throw MacLinkUSBError.iokitFailure(operation: "IOServiceGetMatchingServices", code: kr)
    }
    defer { IOObjectRelease(iter) }

    var services: [io_service_t] = []
    while true {
        let svc = IOIteratorNext(iter)
        if svc == 0 { break }
        let vid = (registryProperty(svc, key: "idVendor") as? NSNumber)?.uint16Value
        let pid = (registryProperty(svc, key: "idProduct") as? NSNumber)?.uint16Value
        if vid == kDisplayLinkVendorID && (productID == nil || pid == productID) {
            services.append(svc)
        } else {
            IOObjectRelease(svc)
        }
    }
    return services
}

private func withDeviceInterface<T>(
    service: io_service_t,
    _ body: (UnsafeMutablePointer<UnsafeMutablePointer<IOUSBDeviceInterface650>?>) throws -> T
) throws -> T {
    var plugin: UnsafeMutablePointer<UnsafeMutablePointer<IOCFPlugInInterface>?>?
    var score: Int32 = 0
    let kr = IOCreatePlugInInterfaceForService(service, uuidUSBDeviceUserClient, uuidIOCFPlugIn, &plugin, &score)
    guard kr == KERN_SUCCESS, let plug = plugin, let plugVtbl = plug.pointee?.pointee else {
        throw MacLinkUSBError.iokitFailure(operation: "IOCreatePlugInInterfaceForService(device)", code: kr)
    }
    var rawPtr: UnsafeMutableRawPointer?
    let hr = plugVtbl.QueryInterface(plug, CFUUIDGetUUIDBytes(uuidUSBDeviceInterface650), &rawPtr)
    _ = plugVtbl.Release(plug)
    guard hr == 0, let devPtr = rawPtr?.assumingMemoryBound(to: UnsafeMutablePointer<IOUSBDeviceInterface650>?.self) else {
        throw MacLinkUSBError.iokitFailure(operation: "QueryInterface(IOUSBDeviceInterface650)", code: hr)
    }
    defer { _ = devPtr.pointee?.pointee.Release(devPtr) }
    return try body(devPtr)
}

private struct PendingInterfaceHeader {
    let num: UInt8
    let alt: UInt8
    let cls: UInt8
    let sub: UInt8
    let proto: UInt8
}

private func parseConfigurationDescriptors(_ raw: UnsafeRawBufferPointer) -> [USBInterfaceDescriptorInfo] {
    var interfaces: [USBInterfaceDescriptorInfo] = []
    var currentIface: PendingInterfaceHeader?
    var currentEndpoints: [USBEndpointInfo] = []
    var currentVendorDesc: Data?

    func flush() {
        if let cur = currentIface {
            interfaces.append(USBInterfaceDescriptorInfo(
                interfaceNumber: cur.num,
                alternateSetting: cur.alt,
                interfaceClass: cur.cls,
                interfaceSubClass: cur.sub,
                interfaceProtocol: cur.proto,
                endpoints: currentEndpoints,
                vendorDescriptorRaw: currentVendorDesc
            ))
        }
        currentIface = nil
        currentEndpoints = []
        currentVendorDesc = nil
    }

    var offset = 0
    while offset + 2 <= raw.count {
        let len = Int(raw[offset])
        let typ = raw[offset + 1]
        if len < 2 || offset + len > raw.count { break }

        switch typ {
        case 0x04 where len >= 9:
            flush()
            currentIface = PendingInterfaceHeader(
                num: raw[offset + 2],
                alt: raw[offset + 3],
                cls: raw[offset + 5],
                sub: raw[offset + 6],
                proto: raw[offset + 7]
            )
        case 0x05 where len >= 7:
            let mps = UInt16(raw[offset + 4]) | (UInt16(raw[offset + 5]) << 8)
            currentEndpoints.append(USBEndpointInfo(
                address: raw[offset + 2],
                transferType: raw[offset + 3],
                maxPacketSize: mps,
                interval: raw[offset + 6],
                maxBurst: nil
            ))
        case 0x30 where len >= 6:
            if let last = currentEndpoints.popLast() {
                currentEndpoints.append(USBEndpointInfo(
                    address: last.address,
                    transferType: last.transferType,
                    maxPacketSize: last.maxPacketSize,
                    interval: last.interval,
                    maxBurst: raw[offset + 2]
                ))
            }
        case 0x5f:
            currentVendorDesc = Data(raw[offset..<(offset + len)])
        default:
            break
        }
        offset += len
    }
    flush()
    return interfaces
}

private func interface0ExclusiveOwner(for deviceService: io_service_t) -> String? {
    var childIter: io_iterator_t = 0
    guard IORegistryEntryGetChildIterator(deviceService, kIOServicePlane, &childIter) == KERN_SUCCESS else {
        return nil
    }
    defer { IOObjectRelease(childIter) }

    while true {
        let child = IOIteratorNext(childIter)
        if child == 0 { break }
        defer { IOObjectRelease(child) }
        let ifNum = (registryProperty(child, key: "bInterfaceNumber") as? NSNumber)?.uint8Value
        if ifNum == 0 {
            return registryProperty(child, key: "UsbExclusiveOwner") as? String
        }
    }
    return nil
}

/// Read-only inspection of all attached DisplayLink USB devices.
/// Safe to execute even while DisplayLink Manager holds exclusive ownership of Interface 0.
public func inspectDisplayLinkDevices(productID: UInt16? = nil) throws -> [DisplayLinkDeviceSnapshot] {
    let services = try findDisplayLinkServices(productID: productID)
    defer { services.forEach { IOObjectRelease($0) } }

    return services.map { svc in
        let vid = (registryProperty(svc, key: "idVendor") as? NSNumber)?.uint16Value ?? kDisplayLinkVendorID
        let pid = (registryProperty(svc, key: "idProduct") as? NSNumber)?.uint16Value ?? 0
        let bcdDev = (registryProperty(svc, key: "bcdDevice") as? NSNumber)?.uint16Value ?? 0
        let bcdUSB = (registryProperty(svc, key: "bcdUSB") as? NSNumber)?.uint16Value ?? 0
        let prodName = (registryProperty(svc, key: "USB Product Name") as? String)
            ?? (registryProperty(svc, key: "kUSBProductString") as? String) ?? "Unknown"
        let vendName = (registryProperty(svc, key: "USB Vendor Name") as? String)
            ?? (registryProperty(svc, key: "kUSBVendorString") as? String) ?? "DisplayLink"
        let serial = (registryProperty(svc, key: "USB Serial Number") as? String)
            ?? (registryProperty(svc, key: "kUSBSerialNumberString") as? String) ?? ""
        let locID = (registryProperty(svc, key: "locationID") as? NSNumber)?.uint32Value ?? 0
        let linkSpeed = (registryProperty(svc, key: "UsbLinkSpeed") as? NSNumber)?.uint64Value
        let usbSpeed = (registryProperty(svc, key: "USBSpeed") as? NSNumber)?.intValue
        let parentOwner = registryProperty(svc, key: "UsbExclusiveOwner") as? String
        let owner = interface0ExclusiveOwner(for: svc) ?? parentOwner

        let ifaces: [USBInterfaceDescriptorInfo] = (try? withDeviceInterface(service: svc) { dev in
            var cfgPtr: IOUSBConfigurationDescriptorPtr?
            let rc = dev.pointee!.pointee.GetConfigurationDescriptorPtr(dev, 0, &cfgPtr)
            guard rc == KERN_SUCCESS, let cfg = cfgPtr else {
                throw MacLinkUSBError.iokitFailure(operation: "GetConfigurationDescriptorPtr", code: rc)
            }
            let totalLen = Int(cfg.pointee.wTotalLength)
            let raw = UnsafeRawBufferPointer(start: cfg, count: totalLen)
            return parseConfigurationDescriptors(raw)
        }) ?? []

        return DisplayLinkDeviceSnapshot(
            vendorID: vid,
            productID: pid,
            bcdDevice: bcdDev,
            bcdUSB: bcdUSB,
            productName: prodName,
            vendorName: vendName,
            serialNumber: serial,
            locationID: locID,
            linkSpeedBps: linkSpeed,
            usbSpeed: usbSpeed,
            exclusiveOwner: owner,
            interfaces: ifaces
        )
    }
}

private typealias USBInterfacePointer = UnsafeMutablePointer<UnsafeMutablePointer<IOUSBInterfaceInterface700>?>

private final class AsyncVideoEventLoop: @unchecked Sendable {
    private let source: CFRunLoopSource
    private let finished = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var _stopRequested = false
    private var _isExited = false
    private var exitHandler: (() -> Void)?
    // Published by the worker before signaling `ready`, then immutable.
    private var runLoop: CFRunLoop!

    var isExited: Bool {
        lock.withLock { _isExited }
    }

    private var stopRequested: Bool {
        lock.withLock { _stopRequested }
    }

    init(source: CFRunLoopSource) {
        self.source = source
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [self] in
            let loop = CFRunLoopGetCurrent()!
            CFRunLoopAddSource(loop, self.source, .defaultMode)
            runLoop = loop
            ready.signal()

            while !stopRequested {
                let result = autoreleasepool {
                    CFRunLoopRunInMode(.defaultMode, 1.0, false)
                }
                if result == .finished {
                    break
                }
            }
            CFRunLoopRemoveSource(loop, self.source, .defaultMode)
            let handler: (() -> Void)? = lock.withLock {
                _isExited = true
                let current = exitHandler
                exitHandler = nil
                return current
            }
            handler?()
            finished.signal()
        }
        thread.name = "maclink.usb.bulk-out"
        thread.qualityOfService = .userInitiated
        thread.start()
        ready.wait()
    }

    func setExitHandler(_ handler: (() -> Void)?) {
        let alreadyExited: Bool = lock.withLock {
            if _isExited {
                return true
            }
            exitHandler = handler
            return false
        }
        if alreadyExited {
            handler?()
        }
    }

    func stopAndJoin() {
        lock.withLock {
            _stopRequested = true
        }
        if isExited {
            finished.wait()
            return
        }
        let loop = runLoop!
        // Stop from inside CFRunLoopRunInMode even if close follows startup immediately.
        CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) {
            CFRunLoopStop(loop)
        }
        CFRunLoopWakeUp(loop)
        finished.wait()
    }
}

private struct VideoTarget {
    let channelId: UInt8
    let sessionByte: UInt8
}

private struct VideoPacketInfo {
    let blockIndex: Int
    let opcode: DL3VideoBlockOpcode
    let target: VideoTarget
    let byteCount: Int
}

private final class AsyncVideoBatch {
    private static let maxInFlight = 32
    private let condition = NSCondition()
    private let intf: USBInterfacePointer
    private let pipeRef: UInt8
    private let timeoutMs: UInt32
    private let eventLoop: AsyncVideoEventLoop
    private let isClosing: () -> Bool
    private var inFlight = 0
    private var waitingCount = 0
    private var bytesSent = 0
    private var lastSubmittedPacket: VideoPacketInfo?
    private var failure: (packet: VideoPacketInfo, code: kern_return_t)?

    private final class Transfer {
        let batch: AsyncVideoBatch
        let packet: VideoPacketInfo
        let buffer: NSData

        init(batch: AsyncVideoBatch, packet: VideoPacketInfo, data: Data) {
            self.batch = batch
            self.packet = packet
            self.buffer = data as NSData
        }
    }

    init(
        intf: USBInterfacePointer,
        pipeRef: UInt8,
        timeoutMs: UInt32,
        eventLoop: AsyncVideoEventLoop,
        isClosing: @escaping () -> Bool = { false }
    ) {
        self.intf = intf
        self.pipeRef = pipeRef
        self.timeoutMs = timeoutMs
        self.eventLoop = eventLoop
        self.isClosing = isClosing
        eventLoop.setExitHandler { [weak self] in
            guard let self else { return }
            self.condition.lock()
            if self.waitingCount > 0 {
                self.condition.broadcast()
            }
            self.condition.unlock()
        }
    }

    func submit(_ data: Data, packet: VideoPacketInfo) -> Bool {
        condition.lock()
        while inFlight == Self.maxInFlight && failure == nil {
            if eventLoop.isExited || isClosing() {
                failure = (packet, kIOReturnAborted)
                let hasInFlight = inFlight > 0
                condition.unlock()
                if hasInFlight {
                    _ = intf.pointee?.pointee.AbortPipe(intf, pipeRef)
                }
                return false
            }
            waitingCount += 1
            _ = condition.wait(until: Date().addingTimeInterval(0.25))
            waitingCount -= 1
        }
        guard failure == nil else {
            condition.unlock()
            return false
        }
        if eventLoop.isExited || isClosing() {
            failure = (packet, kIOReturnAborted)
            let hasInFlight = inFlight > 0
            condition.unlock()
            if hasInFlight {
                _ = intf.pointee?.pointee.AbortPipe(intf, pipeRef)
            }
            return false
        }

        // Reserve the in-flight slot before releasing `condition` so `WritePipeAsyncTO`
        // does not hold the lock across the kernel Mach trap.
        lastSubmittedPacket = packet
        inFlight += 1
        condition.unlock()

        // One packet per transfer. NSData keeps .bytes stable without borrowing a Data
        // pointer past withUnsafeBytes. The bulk OUT API reads the buffer but does not mutate it.
        let transfer = Transfer(batch: self, packet: packet, data: data)
        let context = Unmanaged.passRetained(transfer)
        let code = intf.pointee!.pointee.WritePipeAsyncTO(
            intf,
            pipeRef,
            UnsafeMutableRawPointer(mutating: transfer.buffer.bytes),
            UInt32(packet.byteCount),
            timeoutMs,
            timeoutMs,
            { refcon, result, _ in
                let transfer = Unmanaged<Transfer>.fromOpaque(refcon!).takeRetainedValue()
                transfer.batch.complete(transfer.packet, result: result)
            },
            context.toOpaque()
        )
        guard code == KERN_SUCCESS else {
            context.release() // A rejected submission has no completion callback.
            condition.lock()
            if failure == nil {
                failure = (packet, code)
            }
            inFlight -= 1
            let hasInFlight = inFlight > 0
            if waitingCount > 0 {
                condition.broadcast()
            }
            condition.unlock()
            if hasInFlight {
                _ = intf.pointee?.pointee.AbortPipe(intf, pipeRef)
            }
            if code == kUSBPipeStalled {
                _ = intf.pointee?.pointee.ClearPipeStallBothEnds(intf, pipeRef)
            }
            return false
        }
        return true
    }

    private func complete(_ packet: VideoPacketInfo, result: kern_return_t) {
        var shouldAbort = false
        let isStalled = (result == kUSBPipeStalled)
        condition.lock()
        if result == KERN_SUCCESS {
            bytesSent += packet.byteCount
        } else if failure == nil {
            failure = (packet, result)
            shouldAbort = true
        }
        if shouldAbort || isStalled {
            // Keep `inFlight` non-zero while issuing pipe recovery so `drain()`
            // cannot wake and release `videoLock` (which guards `intf` lifetime).
            let hasOtherInFlight = inFlight > 1
            condition.unlock()
            if shouldAbort && hasOtherInFlight {
                _ = intf.pointee?.pointee.AbortPipe(intf, pipeRef)
            }
            if isStalled {
                _ = intf.pointee?.pointee.ClearPipeStallBothEnds(intf, pipeRef)
            }
            condition.lock()
        }
        inFlight -= 1
        if waitingCount > 0 {
            if failure != nil {
                condition.broadcast()
            } else {
                condition.signal()
            }
        }
        condition.unlock()
    }

    func drain() -> (bytesSent: Int, failure: (packet: VideoPacketInfo, code: kern_return_t)?) {
        defer { eventLoop.setExitHandler(nil) }
        let stallCapSec = Double(timeoutMs) / 1000.0 + 1.0
        var progressDeadline = Date().addingTimeInterval(stallCapSec)
        condition.lock()
        var lastBytes = bytesSent
        var lastInFlight = inFlight
        while inFlight != 0 {
            if eventLoop.isExited {
                if failure == nil, let packet = lastSubmittedPacket {
                    failure = (packet, kIOReturnAborted)
                }
                condition.unlock()
                _ = intf.pointee?.pointee.AbortPipe(intf, pipeRef)
                condition.lock()
                let result = (bytesSent, failure)
                condition.unlock()
                return result
            }
            waitingCount += 1
            let signaled = condition.wait(until: progressDeadline)
            waitingCount -= 1
            if bytesSent != lastBytes || inFlight != lastInFlight {
                lastBytes = bytesSent
                lastInFlight = inFlight
                progressDeadline = Date().addingTimeInterval(stallCapSec)
            } else if !signaled && inFlight != 0 {
                if failure == nil, let packet = lastSubmittedPacket {
                    failure = (packet, kIOReturnTimeout)
                }
                condition.unlock()
                _ = intf.pointee?.pointee.AbortPipe(intf, pipeRef)
                let abortGrace = Date().addingTimeInterval(0.5)
                condition.lock()
                while inFlight != 0 && !eventLoop.isExited {
                    waitingCount += 1
                    let ok = condition.wait(until: abortGrace)
                    waitingCount -= 1
                    if !ok { break }
                }
                let result = (bytesSent, failure)
                condition.unlock()
                return result
            }
        }
        let result = (bytesSent, failure)
        condition.unlock()
        return result
    }
}

/// Pre-allocated page-aligned 32-slot × 4096 B DMA ring buffer for zero-copy async video bulk OUT.
private final class VideoDMABufferPool {
    static let slotCount = 32
    static let slotSize = 4096
    static let maxPayloadSize = 4064 // 16 + ((4064 + 15) & ~15) = 4080 <= 4096

    final class SlotContext {
        let slotIndex: Int
        let buffer: UnsafeMutableRawPointer
        var batch: PooledAsyncVideoBatch?
        var slabIndex: Int = 0
        var byteCount: Int = 0

        init(slotIndex: Int, buffer: UnsafeMutableRawPointer) {
            self.slotIndex = slotIndex
            self.buffer = buffer
        }
    }

    private let base: UnsafeMutableRawPointer
    let slots: [SlotContext]

    init() {
        let totalBytes = Self.slotCount * Self.slotSize
        let allocated = UnsafeMutableRawPointer.allocate(byteCount: totalBytes, alignment: Self.slotSize)
        self.base = allocated
        self.slots = (0..<Self.slotCount).map { index in
            SlotContext(slotIndex: index, buffer: allocated.advanced(by: index * Self.slotSize))
        }
    }

    deinit {
        base.deallocate()
    }
}

private final class PooledAsyncVideoBatch {
    struct FailureInfo {
        let slabIndex: Int
        let byteCount: Int
        let code: kern_return_t
    }

    struct DrainResult {
        let bytesSent: Int
        let failure: FailureInfo?
        let hasOrphanedInFlight: Bool
    }

    private let condition = NSCondition()
    private let intf: USBInterfacePointer
    private let pipeRef: UInt8
    private let timeoutMs: UInt32
    private let eventLoop: AsyncVideoEventLoop
    private let pool: VideoDMABufferPool
    private let isClosing: () -> Bool

    private var freeSlotMask: UInt32 = .max
    private var inFlight = 0
    private var waitingCount = 0
    private var bytesSent = 0
    private var lastSubmittedSlab: (slabIndex: Int, byteCount: Int)?
    private var failure: FailureInfo?

    init(
        intf: USBInterfacePointer,
        pipeRef: UInt8,
        timeoutMs: UInt32,
        eventLoop: AsyncVideoEventLoop,
        pool: VideoDMABufferPool,
        isClosing: @escaping () -> Bool = { false }
    ) {
        self.intf = intf
        self.pipeRef = pipeRef
        self.timeoutMs = timeoutMs
        self.eventLoop = eventLoop
        self.pool = pool
        self.isClosing = isClosing
        eventLoop.setExitHandler { [weak self] in
            guard let self else { return }
            self.condition.lock()
            if self.waitingCount > 0 {
                self.condition.broadcast()
            }
            self.condition.unlock()
        }
    }

    func submit(payload: Data, sessionByte: UInt8, slabIndex: Int) -> Bool {
        let expectedWireBytes = DL3Packet.baseHeaderSize + ((payload.count + 15) & ~15)
        condition.lock()
        while freeSlotMask == 0 && failure == nil {
            if eventLoop.isExited || isClosing() {
                failure = FailureInfo(slabIndex: slabIndex, byteCount: expectedWireBytes, code: kIOReturnAborted)
                let hasInFlight = inFlight > 0
                condition.unlock()
                if hasInFlight {
                    _ = intf.pointee?.pointee.AbortPipe(intf, pipeRef)
                }
                return false
            }
            waitingCount += 1
            _ = condition.wait(until: Date().addingTimeInterval(0.25))
            waitingCount -= 1
        }
        guard failure == nil else {
            condition.unlock()
            return false
        }
        if eventLoop.isExited || isClosing() {
            failure = FailureInfo(slabIndex: slabIndex, byteCount: expectedWireBytes, code: kIOReturnAborted)
            let hasInFlight = inFlight > 0
            condition.unlock()
            if hasInFlight {
                _ = intf.pointee?.pointee.AbortPipe(intf, pipeRef)
            }
            return false
        }

        let slotIndex = freeSlotMask.trailingZeroBitCount
        freeSlotMask &= ~(UInt32(1) << slotIndex)
        inFlight += 1
        lastSubmittedSlab = (slabIndex, expectedWireBytes)
        condition.unlock()

        // Exclusive ownership of `slot` and its 4 KB DMA buffer while unlocked.
        let slot = pool.slots[slotIndex]
        let wireLen = DL3Packet.writeDataOut(payload: payload, sessionByte: sessionByte, into: slot.buffer)
        slot.batch = self
        slot.slabIndex = slabIndex
        slot.byteCount = wireLen

        let context = Unmanaged.passRetained(slot)
        let code = intf.pointee!.pointee.WritePipeAsyncTO(
            intf,
            pipeRef,
            slot.buffer,
            UInt32(wireLen),
            timeoutMs,
            timeoutMs,
            { refcon, result, _ in
                let slot = Unmanaged<VideoDMABufferPool.SlotContext>.fromOpaque(refcon!).takeRetainedValue()
                let batch = slot.batch
                let slabIndex = slot.slabIndex
                let byteCount = slot.byteCount
                let slotIndex = slot.slotIndex
                slot.batch = nil
                batch?.complete(slotIndex: slotIndex, slabIndex: slabIndex, byteCount: byteCount, result: result)
            },
            context.toOpaque()
        )
        guard code == KERN_SUCCESS else {
            slot.batch = nil
            context.release() // A rejected submission has no completion callback.
            condition.lock()
            if failure == nil {
                failure = FailureInfo(slabIndex: slabIndex, byteCount: wireLen, code: code)
            }
            freeSlotMask |= (UInt32(1) << slotIndex)
            inFlight -= 1
            let hasInFlight = inFlight > 0
            if waitingCount > 0 {
                condition.broadcast()
            }
            condition.unlock()
            if hasInFlight {
                _ = intf.pointee?.pointee.AbortPipe(intf, pipeRef)
            }
            if code == kUSBPipeStalled {
                _ = intf.pointee?.pointee.ClearPipeStallBothEnds(intf, pipeRef)
            }
            return false
        }
        return true
    }

    private func complete(slotIndex: Int, slabIndex: Int, byteCount: Int, result: kern_return_t) {
        var shouldAbort = false
        let isStalled = (result == kUSBPipeStalled)
        condition.lock()
        if result == KERN_SUCCESS {
            bytesSent += byteCount
        } else if failure == nil {
            failure = FailureInfo(slabIndex: slabIndex, byteCount: byteCount, code: result)
            shouldAbort = true
        }
        if shouldAbort || isStalled {
            // Keep `inFlight` non-zero while issuing pipe recovery so `drain()`
            // cannot wake and release `videoLock` (which guards `intf` lifetime).
            let hasOtherInFlight = inFlight > 1
            condition.unlock()
            if shouldAbort && hasOtherInFlight {
                _ = intf.pointee?.pointee.AbortPipe(intf, pipeRef)
            }
            if isStalled {
                _ = intf.pointee?.pointee.ClearPipeStallBothEnds(intf, pipeRef)
            }
            condition.lock()
        }
        freeSlotMask |= (UInt32(1) << slotIndex)
        inFlight -= 1
        if waitingCount > 0 {
            if failure != nil {
                condition.broadcast()
            } else {
                condition.signal()
            }
        }
        condition.unlock()
    }

    func drain() -> DrainResult {
        defer { eventLoop.setExitHandler(nil) }
        let stallCapSec = Double(timeoutMs) / 1000.0 + 1.0
        var progressDeadline = Date().addingTimeInterval(stallCapSec)
        condition.lock()
        var lastBytes = bytesSent
        var lastInFlight = inFlight
        while inFlight != 0 {
            if eventLoop.isExited {
                if failure == nil, let last = lastSubmittedSlab {
                    failure = FailureInfo(slabIndex: last.slabIndex, byteCount: last.byteCount, code: kIOReturnAborted)
                }
                condition.unlock()
                _ = intf.pointee?.pointee.AbortPipe(intf, pipeRef)
                condition.lock()
                let result = DrainResult(bytesSent: bytesSent, failure: failure, hasOrphanedInFlight: inFlight != 0)
                condition.unlock()
                return result
            }
            waitingCount += 1
            let signaled = condition.wait(until: progressDeadline)
            waitingCount -= 1
            if bytesSent != lastBytes || inFlight != lastInFlight {
                lastBytes = bytesSent
                lastInFlight = inFlight
                progressDeadline = Date().addingTimeInterval(stallCapSec)
            } else if !signaled && inFlight != 0 {
                if failure == nil, let last = lastSubmittedSlab {
                    failure = FailureInfo(slabIndex: last.slabIndex, byteCount: last.byteCount, code: kIOReturnTimeout)
                }
                condition.unlock()
                _ = intf.pointee?.pointee.AbortPipe(intf, pipeRef)
                let abortGrace = Date().addingTimeInterval(0.5)
                condition.lock()
                while inFlight != 0 && !eventLoop.isExited {
                    waitingCount += 1
                    let ok = condition.wait(until: abortGrace)
                    waitingCount -= 1
                    if !ok { break }
                }
                let result = DrainResult(bytesSent: bytesSent, failure: failure, hasOrphanedInFlight: inFlight != 0)
                condition.unlock()
                return result
            }
        }
        let result = DrainResult(bytesSent: bytesSent, failure: failure, hasOrphanedInFlight: false)
        condition.unlock()
        return result
    }
}

/// Active userspace IOKit session bound to DisplayLink DL3 Interface 0 (bInterfaceProtocol = 3).
public final class DL3USBTransport {
    public struct PipeMap {
        public let controlOut: UInt8 // EP 0x02
        public let controlIn: UInt8  // EP 0x84
        public let videoOut: [UInt8: UInt8] // EP address -> IOKit pipeRef (0x08, 0x0a, 0x0b, 0x0c)
    }

    // Protects `ifacePtr` and `isClosing` so `close()` can issue immediate `AbortPipe`
    // before acquiring `controlLock`/`videoLock`. Lock hierarchy: controlLock -> videoLock -> stateLock.
    private let stateLock = NSLock()
    private var ifacePtr: USBInterfacePointer?
    private var isClosing = false
    public let serialNumber: String
    public let pipes: PipeMap
    private var _extHeaderOffset: UInt8 = 0
    private var _outSessionByte: UInt8 = 0
    private var _inSessionByte: UInt8 = 0
    public var extHeaderOffset: UInt8 { controlLock.withLock { _extHeaderOffset } }
    public var outSessionByte: UInt8 { controlLock.withLock { _outSessionByte } }
    public var inSessionByte: UInt8 { controlLock.withLock { _inSessionByte } }
    /// Session bytes by logical channel. Dual sessions share a wire channel but use separate keys.
    public var videoSessions: [UInt8: UInt8] { videoLock.withLock { videoSessionBytes } }

    // Control exchanges lock across calls to the public read/write primitives.
    private let controlLock = NSRecursiveLock()
    private var controlReadBuffer = Data(count: 8192)
    private var nextSequence: UInt16 = 0
    private let videoLock = NSLock()
    private var videoSessionBytes: [UInt8: UInt8] = [:]
    private var didTryAsyncVideo = false
    private var asyncVideoEventLoop: AsyncVideoEventLoop?
    private var videoDMABufferPool: VideoDMABufferPool?

    private func currentInterface() -> USBInterfacePointer? {
        stateLock.withLock { isClosing ? nil : ifacePtr }
    }

    public init(productID: UInt16? = 0x6000) throws {
        let services = try findDisplayLinkServices(productID: productID)
        guard let devSvc = services.first else {
            services.forEach { IOObjectRelease($0) }
            throw MacLinkUSBError.deviceNotFound(vendorID: kDisplayLinkVendorID, productID: productID)
        }
        defer { services.forEach { IOObjectRelease($0) } }

        let owner = registryProperty(devSvc, key: "UsbExclusiveOwner") as? String
        let serial = (registryProperty(devSvc, key: "USB Serial Number") as? String)
            ?? (registryProperty(devSvc, key: kUSBSerialNumberString) as? String)
            ?? ""

        // Find Interface #0 child service directly in IORegistry (avoids opening the parent composite device exclusively)
        var childIter: io_iterator_t = 0
        let krChild = IORegistryEntryGetChildIterator(devSvc, kIOServicePlane, &childIter)
        guard krChild == KERN_SUCCESS else {
            throw MacLinkUSBError.iokitFailure(operation: "IORegistryEntryGetChildIterator", code: krChild)
        }
        defer { IOObjectRelease(childIter) }

        var targetIfaceSvc: io_service_t = 0
        while true {
            let child = IOIteratorNext(childIter)
            if child == 0 { break }
            let ifNum = (registryProperty(child, key: "bInterfaceNumber") as? NSNumber)?.uint8Value
            if ifNum == 0 {
                targetIfaceSvc = child
                break
            }
            IOObjectRelease(child)
        }
        guard targetIfaceSvc != 0 else {
            throw MacLinkUSBError.interfaceNotFound(interfaceNumber: 0)
        }
        defer { IOObjectRelease(targetIfaceSvc) }

        let ifaceOwner = (registryProperty(targetIfaceSvc, key: "UsbExclusiveOwner") as? String) ?? owner

        var plugin: UnsafeMutablePointer<UnsafeMutablePointer<IOCFPlugInInterface>?>?
        var score: Int32 = 0
        let krPlug = IOCreatePlugInInterfaceForService(
            targetIfaceSvc,
            uuidUSBInterfaceUserClient,
            uuidIOCFPlugIn,
            &plugin,
            &score
        )
        guard krPlug == KERN_SUCCESS, let plug = plugin, let plugVtbl = plug.pointee?.pointee else {
            throw MacLinkUSBError.iokitFailure(operation: "IOCreatePlugInInterfaceForService(interface)", code: krPlug)
        }
        var rawPtr: UnsafeMutableRawPointer?
        let hr = plugVtbl.QueryInterface(plug, CFUUIDGetUUIDBytes(uuidUSBInterfaceInterface700), &rawPtr)
        _ = plugVtbl.Release(plug)
        guard hr == 0, let intf = rawPtr?.assumingMemoryBound(to: UnsafeMutablePointer<IOUSBInterfaceInterface700>?.self) else {
            throw MacLinkUSBError.iokitFailure(operation: "QueryInterface(IOUSBInterfaceInterface700)", code: hr)
        }

        let krOpen = intf.pointee!.pointee.USBInterfaceOpen(intf)
        if krOpen == kIOReturnExclusiveAccess {
            _ = intf.pointee!.pointee.Release(intf)
            throw MacLinkUSBError.exclusiveAccessHeld(owner: ifaceOwner)
        }
        guard krOpen == KERN_SUCCESS else {
            _ = intf.pointee!.pointee.Release(intf)
            throw MacLinkUSBError.iokitFailure(operation: "USBInterfaceOpen", code: krOpen)
        }

        var numEndpoints: UInt8 = 0
        let krNum = intf.pointee!.pointee.GetNumEndpoints(intf, &numEndpoints)
        guard krNum == KERN_SUCCESS else {
            _ = intf.pointee!.pointee.USBInterfaceClose(intf)
            _ = intf.pointee!.pointee.Release(intf)
            throw MacLinkUSBError.iokitFailure(operation: "GetNumEndpoints", code: krNum)
        }

        var ctrlOut: UInt8?
        var ctrlIn: UInt8?
        var videoPipes: [UInt8: UInt8] = [:]

        if numEndpoints > 0 {
            for pipeRef in UInt8(1)...numEndpoints {
                var dir: UInt8 = 0
                var epNum: UInt8 = 0
                var xferType: UInt8 = 0
                var mps: UInt16 = 0
                var interval: UInt8 = 0
                let rc = intf.pointee!.pointee.GetPipeProperties(intf, pipeRef, &dir, &epNum, &xferType, &mps, &interval)
                guard rc == KERN_SUCCESS else { continue }
                let epAddr = epNum | ((dir == 1) ? 0x80 : 0x00)
                if epAddr == 0x02 {
                    ctrlOut = pipeRef
                } else if epAddr == 0x84 {
                    ctrlIn = pipeRef
                } else if dir == 0 && xferType == 2 {
                    videoPipes[epAddr] = pipeRef
                }
            }
        }

        guard let outPipe = ctrlOut else {
            _ = intf.pointee!.pointee.USBInterfaceClose(intf)
            _ = intf.pointee!.pointee.Release(intf)
            throw MacLinkUSBError.missingEndpoint(address: 0x02)
        }
        guard let inPipe = ctrlIn else {
            _ = intf.pointee!.pointee.USBInterfaceClose(intf)
            _ = intf.pointee!.pointee.Release(intf)
            throw MacLinkUSBError.missingEndpoint(address: 0x84)
        }

        self.ifacePtr = intf
        self.serialNumber = serial
        self.pipes = PipeMap(controlOut: outPipe, controlIn: inPipe, videoOut: videoPipes)
    }

    deinit {
        close()
    }

    public func close() {
        let intfToClose: USBInterfacePointer? = stateLock.withLock {
            guard !isClosing, let intf = ifacePtr else { return nil }
            isClosing = true
            return intf
        }
        guard let intf = intfToClose else { return }

        // Immediately abort pending kernel URBs before waiting on controlLock/videoLock
        // so blocked ReadPipeTO/WritePipeTO calls unblock right away. Safe against UAF
        // because only this winning caller can close/release `intf`.
        _ = intf.pointee?.pointee.AbortPipe(intf, pipes.controlOut)
        _ = intf.pointee?.pointee.AbortPipe(intf, pipes.controlIn)
        for pipeRef in pipes.videoOut.values {
            _ = intf.pointee?.pointee.AbortPipe(intf, pipeRef)
        }

        controlLock.lock()
        defer { controlLock.unlock() }
        videoLock.lock()
        defer { videoLock.unlock() }

        stateLock.withLock {
            ifacePtr = nil
        }
        // Re-abort under both locks in case a transfer started between the pre-lock abort and lock acquisition.
        _ = intf.pointee?.pointee.AbortPipe(intf, pipes.controlOut)
        _ = intf.pointee?.pointee.AbortPipe(intf, pipes.controlIn)
        for pipeRef in pipes.videoOut.values {
            _ = intf.pointee?.pointee.AbortPipe(intf, pipeRef)
        }
        // The video lock is held through every batch's last callback.
        asyncVideoEventLoop?.stopAndJoin()
        asyncVideoEventLoop = nil
        videoDMABufferPool = nil
        _ = intf.pointee?.pointee.USBInterfaceClose(intf)
        _ = intf.pointee?.pointee.Release(intf)
    }

    public func writeControl(_ data: Data, timeoutMs: UInt32 = 1000) throws {
        try controlLock.withLock {
            try writePipe(pipeRef: pipes.controlOut, endpointAddress: 0x02, data: data, timeoutMs: timeoutMs)
        }
    }

    public func readControl(maxLength: Int = 4096, timeoutMs: UInt32 = 250) throws -> Data? {
        guard maxLength > 0 && maxLength <= Int(UInt32.max) else {
            throw MacLinkUSBError.iokitFailure(operation: "ReadPipeTO(invalid maxLength)", code: kIOReturnBadArgument)
        }
        controlLock.lock()
        defer { controlLock.unlock() }
        guard let intf = currentInterface() else {
            throw MacLinkUSBError.iokitFailure(operation: "ReadPipeTO(closed)", code: kIOReturnNotOpen)
        }
        var readLen = UInt32(maxLength)
        if maxLength <= controlReadBuffer.count {
            let kr = controlReadBuffer.withUnsafeMutableBytes { ptr -> kern_return_t in
                intf.pointee!.pointee.ReadPipeTO(
                    intf,
                    pipes.controlIn,
                    ptr.baseAddress,
                    &readLen,
                    timeoutMs,
                    timeoutMs
                )
            }
            if kr == kUSBTransactionTimeout || kr == kIOReturnTimeout {
                return nil
            }
            if kr == kUSBPipeStalled {
                _ = intf.pointee?.pointee.ClearPipeStallBothEnds(intf, pipes.controlIn)
            }
            guard kr == KERN_SUCCESS else {
                throw MacLinkUSBError.iokitFailure(operation: "ReadPipeTO(EP 0x84)", code: kr)
            }
            let count = min(Int(readLen), maxLength)
            return controlReadBuffer.withUnsafeBytes { ptr in
                guard count > 0, let base = ptr.baseAddress else { return Data() }
                return Data(bytes: base, count: count)
            }
        }
        var buf = Data(count: maxLength)
        let kr = buf.withUnsafeMutableBytes { ptr -> kern_return_t in
            intf.pointee!.pointee.ReadPipeTO(
                intf,
                pipes.controlIn,
                ptr.baseAddress,
                &readLen,
                timeoutMs,
                timeoutMs
            )
        }
        if kr == kUSBTransactionTimeout || kr == kIOReturnTimeout {
            return nil
        }
        if kr == kUSBPipeStalled {
            _ = intf.pointee?.pointee.ClearPipeStallBothEnds(intf, pipes.controlIn)
        }
        guard kr == KERN_SUCCESS else {
            throw MacLinkUSBError.iokitFailure(operation: "ReadPipeTO(EP 0x84)", code: kr)
        }
        return buf.prefix(min(Int(readLen), maxLength))
    }

    /// Perform the DL3 RESET handshake:
    /// sends a 16-byte RESET (`len=12, type=1, flags=0x10`) and waits for the echoed RESET (`pkt[4] == 1`).
    public func performResetHandshake(maxAttempts: Int = 50) throws -> DL3Packet {
        controlLock.lock()
        defer { controlLock.unlock() }
        let attempts = max(0, maxAttempts)
        let resetBytes = DL3Packet.resetHandshake().encode()
        for _ in 0..<attempts {
            try writeControl(resetBytes, timeoutMs: 100)
            if let replyRaw = try readControl(maxLength: 512, timeoutMs: 20),
               replyRaw.count >= DL3Packet.baseHeaderSize,
               let pkt = try? DL3Packet.decode(replyRaw),
               pkt.type == .reset {
                self._extHeaderOffset = pkt.extHeaderOffset
                return pkt
            }
        }
        throw DL3ProtocolError.resetTimeout
    }

    /// Drain any stale buffered packets from EP 0x84 before opening sessions.
    public func drainControlIn(maxReads: Int = 8) {
        controlLock.lock()
        defer { controlLock.unlock() }
        let reads = max(0, maxReads)
        for _ in 0..<reads {
            guard let raw = try? readControl(maxLength: 4096, timeoutMs: 15), !raw.isEmpty else {
                break
            }
        }
    }

    /// Open plaintext DL3 RPC OUT (channel 4 -> EP 0x02) and IN (channel 5 -> EP 0x84) sessions
    /// using 32-byte TRANS frames.
    public func openControlSessions(outSeq: UInt8 = 0, inSeq: UInt8 = 1) throws {
        controlLock.lock()
        defer { controlLock.unlock() }
        try writeControl(DL3Packet.channelReset().encode(), timeoutMs: 200)
        drainControlIn()

        let outOpen = DL3Packet.openOutSession(channelId: 4, sessionSeq: outSeq, epoch: 1)
        let inOpen = DL3Packet.openInSession(channelId: 5, sessionSeq: inSeq, epoch: 1)
        self._outSessionByte = outOpen.sessionByteValue
        self._inSessionByte = inOpen.sessionByteValue

        try writeControl(outOpen.encode(), timeoutMs: 500)
        try writeControl(inOpen.encode(), timeoutMs: 500)
    }

    /// Map DL-6950 logical video channel ID to its USB bulk OUT endpoint address.
    /// Command/render sessions use `channelId | 0x10` on the same bulk OUT endpoint (`0x00`/`0x10 -> EP 0x08`).
    public static func videoEndpointAddress(forChannel channelId: UInt8) -> UInt8? {
        switch channelId & 0x0f {
        case 0: return 0x08
        case 1: return 0x0b
        case 10: return 0x0a
        case 11: return 0x0c
        default: return nil
        }
    }

    /// Send the 144-byte initial `MAP` packet (`type = 3`) on `EP 0x02`.
    public func sendInitialMap(timeoutMs: UInt32 = 500) throws {
        controlLock.lock()
        defer { controlLock.unlock() }
        try writeControl(DL3Packet.initialMap().encode(), timeoutMs: timeoutMs)
    }

    /// Open a plaintext DL3 video OUT session on one of the bulk video channels
    /// (`0x00`/`0x10` -> EP 0x08, `0x01`/`0x11` -> EP 0x0b, `0x0a`/`0x1a` -> EP 0x0a, `0x0b`/`0x1b` -> EP 0x0c).
    /// Wire byte 16 carries the full `channelId` (including bit 4 `0x10`) and wire byte 9 is `0x00`.
    public func openVideoChannel(
        channelId: UInt8 = 0x00,
        sessionSeq: UInt8 = 0,
        epoch: UInt8 = 0,
        sessionFlags: UInt16 = 0,
        timeoutMs: UInt32 = 500
    ) throws {
        try videoLock.withLock {
            videoSessionBytes[channelId] = try openVideoSession(
                channelId: channelId,
                sessionSeq: sessionSeq,
                epoch: epoch,
                sessionFlags: sessionFlags,
                timeoutMs: timeoutMs
            )
        }
    }

    /// Open two sessions on the same wire channel. Session B's bit 4 is in the flags, not the channel ID.
    public func openDualVideoSessions(
        channelId: UInt8 = 0x00,
        seqA: UInt8 = 2,
        seqB: UInt8 = 3,
        epoch: UInt8 = 1
    ) throws -> (sessionA: UInt8, sessionB: UInt8) {
        try videoLock.withLock {
            let sessionA = try openVideoSession(
                channelId: channelId, sessionSeq: seqA, epoch: epoch, sessionFlags: 0x0000
            )
            videoSessionBytes[channelId] = sessionA
            let sessionB = try openVideoSession(
                channelId: channelId, sessionSeq: seqB, epoch: epoch, sessionFlags: 0x0010
            )
            videoSessionBytes[channelId ^ 0x10] = sessionB
            return (sessionA, sessionB)
        }
    }

    private func openVideoSession(
        channelId: UInt8, sessionSeq: UInt8, epoch: UInt8, sessionFlags: UInt16, timeoutMs: UInt32 = 500
    ) throws -> UInt8 {
        let (epAddr, pipeRef) = try videoPipe(forChannel: channelId)
        let packet = DL3Packet.openOutSession(
            channelId: channelId, sessionSeq: sessionSeq, epoch: epoch, sessionFlags: sessionFlags
        )
        try writePipe(pipeRef: pipeRef, endpointAddress: epAddr, data: packet.encode(), timeoutMs: timeoutMs)
        return packet.sessionByteValue
    }

    /// Write a pre-framed raw DL3 packet directly to a video bulk OUT endpoint.
    public func writeVideoRaw(channelId: UInt8, data: Data, timeoutMs: UInt32 = 1000) throws {
        try videoLock.withLock {
            let (epAddr, pipeRef) = try videoPipe(forChannel: channelId)
            try writePipe(pipeRef: pipeRef, endpointAddress: epAddr, data: data, timeoutMs: timeoutMs)
        }
    }

    /// Transmit a sequence of `DL3DataBlock` video payloads framed in 16-byte-padded DL3 `DATA` packets.
    public func sendVideoBlocks(_ blocks: [DL3DataBlock], channelId: UInt8 = 0, timeoutMs: UInt32 = 1000) throws -> Int {
        try videoLock.withLock {
            let session = videoSessionBytes[channelId] ?? DL3Packet.sessionByte(sessionSeq: 2, epoch: 1)
            let target = VideoTarget(channelId: channelId, sessionByte: session)
            return try sendVideoPackets(blocks, channelId: channelId, timeoutMs: timeoutMs, method: "sendVideoBlocks") {
                _, _ in (target, nil)
            }
        }
    }

    /// Transmit video blocks using config subchannel routing.
    /// Config blocks go on `baseChannel | 0x10`; frame data blocks go on `baseChannel`.
    public func sendRoutedVideoBlocks(
        _ blocks: [DL3DataBlock],
        baseChannel: UInt8 = 0,
        timeoutMs: UInt32 = 1000
    ) throws -> Int {
        try videoLock.withLock {
            let dataCh = baseChannel & 0x0f
            let cfgCh = dataCh | 0x10
            let dataSession = videoSessionBytes[dataCh] ?? DL3Packet.sessionByte(sessionSeq: 2, epoch: 1)
            let dataTarget = VideoTarget(channelId: dataCh, sessionByte: dataSession)
            let cfgTarget = VideoTarget(channelId: cfgCh, sessionByte: videoSessionBytes[cfgCh] ?? dataSession)
            return try sendVideoPackets(blocks, channelId: dataCh, timeoutMs: timeoutMs, method: "sendRoutedVideoBlocks") {
                opcode, _ in (opcode.usesConfigSubchannel ? cfgTarget : dataTarget, nil)
            }
        }
    }

    /// Route on the encoded opcode and the tile group's y-pixel bit 4.
    /// A block missing bytes required to classify it has no target.
    public static func dualSessionRouteTargets(forEncodedBlock encoded: Data) -> (sendA: Bool, sendB: Bool) {
        guard encoded.count > 2 else { return (false, false) }
        let start = encoded.startIndex
        switch encoded[start + 2] {
        case DL3VideoBlockOpcode.presentFrame.rawValue, DL3VideoBlockOpcode.rawRect.rawValue:
            return (true, false)
        case DL3VideoBlockOpcode.codec4TileGroup.rawValue, DL3VideoBlockOpcode.clearTileGroup.rawValue:
            guard encoded.count > 6 else { return (false, false) }
            let oddRow = encoded[start + 6] & 0x10 != 0
            return (!oddRow, oddRow)
        default:
            return (true, true)
        }
    }

    /// Transmit blocks to two sessions sharing one bulk OUT pipe, duplicating blocks that target both.
    public func sendDualSessionBlocks(
        _ blocks: [DL3DataBlock],
        channelId: UInt8 = 0x00,
        sessionA: UInt8,
        sessionB: UInt8,
        timeoutMs: UInt32 = 2500
    ) throws -> Int {
        try videoLock.withLock {
            let targetA = VideoTarget(channelId: channelId, sessionByte: sessionA)
            let targetB = VideoTarget(channelId: channelId, sessionByte: sessionB)
            return try sendVideoPackets(blocks, channelId: channelId, timeoutMs: timeoutMs, method: "sendDualSessionBlocks") {
                _, encoded in
                let targets = Self.dualSessionRouteTargets(forEncodedBlock: encoded)
                if targets.sendA { return (targetA, targets.sendB ? targetB : nil) }
                if targets.sendB { return (targetB, nil) }
                throw DL3ProtocolError.packetTooShort(expectedAtLeast: 7, actual: encoded.count)
            }
        }
    }

    /// Transmits pre-coalesced `DL3DataBlock` payload slabs (`<= 4064B` each) over async bulk OUT
    /// using a pre-allocated 32-slot 4 KB DMA buffer pool with zero per-packet heap allocations.
    public func sendCoalescedVideoPayloads(
        _ payloads: [Data],
        baseChannel: UInt8 = 0,
        timeoutMs: UInt32 = 2500
    ) throws -> Int {
        try videoLock.withLock {
            let dataCh = baseChannel & 0x0f
            let (epAddr, pipeRef) = try videoPipe(forChannel: dataCh)
            guard !payloads.isEmpty else { return 0 }
            let dataSession = videoSessionBytes[dataCh] ?? DL3Packet.sessionByte(sessionSeq: 2, epoch: 1)

            func failure(
                _ operation: String,
                _ code: kern_return_t,
                slabIndex: Int,
                byteCount: Int,
                sent: Int
            ) -> MacLinkUSBError {
                let detail = String(
                    format: "%@ at slab#%d/%d len=%dB ch=0x%02x session=0x%02x sent=%dB",
                    operation, slabIndex, payloads.count, byteCount, dataCh, dataSession, sent
                )
                fputs("  [sendCoalescedVideoPayloads] \(detail)\n", stderr)
                return .iokitFailure(operation: detail, code: code)
            }

            let canUsePooledAsync = !payloads.contains { $0.count > VideoDMABufferPool.maxPayloadSize }
            if canUsePooledAsync,
               let intf = currentInterface(),
               let loop = ensureAsyncVideoEventLoop(intf: intf) {
                let pool: VideoDMABufferPool
                if let existing = videoDMABufferPool {
                    pool = existing
                } else {
                    let created = VideoDMABufferPool()
                    videoDMABufferPool = created
                    pool = created
                }

                let batch = PooledAsyncVideoBatch(
                    intf: intf,
                    pipeRef: pipeRef,
                    timeoutMs: timeoutMs,
                    eventLoop: loop,
                    pool: pool,
                    isClosing: { [weak self] in self?.stateLock.withLock { self?.isClosing ?? true } ?? true }
                )
                for (index, payload) in payloads.enumerated() {
                    guard !payload.isEmpty else { continue }
                    guard batch.submit(payload: payload, sessionByte: dataSession, slabIndex: index) else {
                        break
                    }
                }
                let result = batch.drain()
                if result.hasOrphanedInFlight {
                    // Abandon our reference so orphaned URBs keep the old pool alive while future sends allocate fresh.
                    videoDMABufferPool = nil
                }
                if let failed = result.failure {
                    let operation = String(format: "WritePipeAsyncTO(EP 0x%02x)", epAddr)
                    throw failure(
                        operation,
                        failed.code,
                        slabIndex: failed.slabIndex,
                        byteCount: failed.byteCount,
                        sent: result.bytesSent
                    )
                }
                return result.bytesSent
            }

            // Synchronous fallback when any slab exceeds 4064B or the async event loop is unavailable.
            var bytesSent = 0
            for (index, payload) in payloads.enumerated() {
                guard !payload.isEmpty else { continue }
                let framed = DL3Packet.rpcDataOut(payload: payload, sessionByte: dataSession).encode()
                do {
                    try writePipe(pipeRef: pipeRef, endpointAddress: epAddr, data: framed, timeoutMs: timeoutMs)
                } catch let MacLinkUSBError.iokitFailure(operation, code) {
                    if let intf = currentInterface() {
                        _ = intf.pointee?.pointee.AbortPipe(intf, pipeRef)
                    }
                    throw failure(operation, code, slabIndex: index, byteCount: framed.count, sent: bytesSent)
                }
                bytesSent += framed.count
            }
            return bytesSent
        }
    }

    // Caller must hold `videoLock`.
    private func ensureAsyncVideoEventLoop(intf: USBInterfacePointer) -> AsyncVideoEventLoop? {
        if !didTryAsyncVideo {
            didTryAsyncVideo = true
            var source: Unmanaged<CFRunLoopSource>?
            let code = intf.pointee!.pointee.CreateInterfaceAsyncEventSource(intf, &source)
            if code == KERN_SUCCESS, let source {
                asyncVideoEventLoop = AsyncVideoEventLoop(source: source.takeRetainedValue())
            }
        }
        guard let loop = asyncVideoEventLoop, !loop.isExited else { return nil }
        return loop
    }

    private func videoPipe(forChannel channelId: UInt8) throws -> (endpointAddress: UInt8, pipeRef: UInt8) {
        let epAddr = Self.videoEndpointAddress(forChannel: channelId)
        guard let epAddr, let pipeRef = pipes.videoOut[epAddr] else {
            throw MacLinkUSBError.missingEndpoint(address: epAddr ?? 0x08)
        }
        return (epAddr, pipeRef)
    }

    // The caller holds videoLock, which keeps sends ordered and close out of the batch.
    private func sendVideoPackets(
        _ blocks: [DL3DataBlock],
        channelId: UInt8,
        timeoutMs: UInt32,
        method: String,
        route: (DL3VideoBlockOpcode, Data) throws -> (VideoTarget, VideoTarget?)
    ) throws -> Int {
        let (epAddr, pipeRef) = try videoPipe(forChannel: channelId)
        guard !blocks.isEmpty else { return 0 }

        // Uncompressed `0x03 RawRect` streams transmit ~10,000 × 2060B strips (~20.8 MB/frame);
        // flooding them 32-deep via WritePipeAsyncTO / 4064B coalescing overflows the DL-6950's
        // 48 KB USB FIFO and hard-reboots the dock. Keep RawRect strictly 1-deep synchronous and
        // uncoalesced, reserving 32-deep async + 4064B coalescing for compressed Type-2 (`0x40`).
        let useAsyncAndCoalescing = !blocks.contains { $0.opcode == .rawRect }
        var batch: AsyncVideoBatch?
        if useAsyncAndCoalescing,
           let intf = currentInterface(),
           let loop = ensureAsyncVideoEventLoop(intf: intf) {
            batch = AsyncVideoBatch(
                intf: intf,
                pipeRef: pipeRef,
                timeoutMs: timeoutMs,
                eventLoop: loop,
                isClosing: { [weak self] in self?.stateLock.withLock { self?.isClosing ?? true } ?? true }
            )
        }

        var bytesSent = 0
        func failure(_ operation: String, _ code: kern_return_t, at packet: VideoPacketInfo) -> MacLinkUSBError {
            let detail = String(
                format: "%@ at blk#%d/%d op=0x%02x len=%dB ch=0x%02x session=0x%02x sent=%dB",
                operation, packet.blockIndex, blocks.count, packet.opcode.rawValue, packet.byteCount,
                packet.target.channelId, packet.target.sessionByte, bytesSent
            )
            fputs("  [\(method)] \(detail)\n", stderr)
            return .iokitFailure(operation: detail, code: code)
        }

        func send(_ payload: Data, at index: Int, opcode: DL3VideoBlockOpcode, to target: VideoTarget) throws -> Bool {
            let framed = DL3Packet.rpcDataOut(payload: payload, sessionByte: target.sessionByte).encode()
            let packet = VideoPacketInfo(blockIndex: index, opcode: opcode, target: target, byteCount: framed.count)
            if let batch {
                return batch.submit(framed, packet: packet)
            }
            do {
                try writePipe(pipeRef: pipeRef, endpointAddress: epAddr, data: framed, timeoutMs: timeoutMs)
            } catch let MacLinkUSBError.iokitFailure(operation, code) {
                if let intf = currentInterface() {
                    _ = intf.pointee?.pointee.AbortPipe(intf, pipeRef)
                }
                throw failure(operation, code, at: packet)
            }
            bytesSent += framed.count
            return true
        }

        func drain() throws {
            guard let batch else { return }
            let result = batch.drain()
            bytesSent = result.bytesSent
            if let failed = result.failure {
                let operation = String(format: "WritePipeAsyncTO(EP 0x%02x)", epAddr)
                throw failure(operation, failed.code, at: failed.packet)
            }
        }

        // Pack consecutive single-target `DL3DataBlock`s into a single `DATA` packet up to `0xfe0` (4064B)
        // so thousands of small `0x40` tile groups ship in ~65 bulk transfers (~1-3 ms) instead of thousands.
        let maxCoalescedPayload = 4064
        var pendingPayload = Data()
        pendingPayload.reserveCapacity(maxCoalescedPayload)
        var pendingTarget: VideoTarget?
        var pendingIndex = 0
        var pendingOpcode: DL3VideoBlockOpcode = .frameSync

        func flushPending() throws -> Bool {
            guard !pendingPayload.isEmpty, let target = pendingTarget else { return true }
            let ok = try send(pendingPayload, at: pendingIndex, opcode: pendingOpcode, to: target)
            pendingPayload.removeAll(keepingCapacity: true)
            pendingTarget = nil
            return ok
        }

        do {
            for (index, block) in blocks.enumerated() {
                let encoded = block.encode()
                let (first, second) = try route(block.opcode, encoded)
                if useAsyncAndCoalescing, second == nil, encoded.count <= maxCoalescedPayload {
                    if let curTarget = pendingTarget,
                       curTarget.channelId == first.channelId,
                       curTarget.sessionByte == first.sessionByte,
                       pendingPayload.count + encoded.count <= maxCoalescedPayload {
                        pendingPayload.append(encoded)
                        pendingIndex = index
                        pendingOpcode = block.opcode
                    } else {
                        guard try flushPending() else { break }
                        pendingPayload.append(encoded)
                        pendingTarget = first
                        pendingIndex = index
                        pendingOpcode = block.opcode
                    }
                } else {
                    guard try flushPending() else { break }
                    guard try send(encoded, at: index, opcode: block.opcode, to: first) else { break }
                    if let second, try !send(encoded, at: index, opcode: block.opcode, to: second) {
                        break
                    }
                }
            }
            _ = try flushPending()
        } catch {
            try drain()
            throw error
        }
        try drain()
        return bytesSent
    }

    // The caller holds controlLock or videoLock.
    private func writePipe(pipeRef: UInt8, endpointAddress: UInt8, data: Data, timeoutMs: UInt32) throws {
        guard let intf = currentInterface() else {
            throw MacLinkUSBError.iokitFailure(operation: "WritePipeTO(closed)", code: kIOReturnNotOpen)
        }
        let kr = data.withUnsafeBytes { buf -> kern_return_t in
            intf.pointee!.pointee.WritePipeTO(
                intf,
                pipeRef,
                UnsafeMutableRawPointer(mutating: buf.baseAddress),
                UInt32(buf.count),
                timeoutMs,
                timeoutMs
            )
        }
        if kr == kUSBPipeStalled {
            _ = intf.pointee?.pointee.ClearPipeStallBothEnds(intf, pipeRef)
        }
        guard kr == KERN_SUCCESS else {
            throw MacLinkUSBError.iokitFailure(
                operation: String(format: "WritePipeTO(EP 0x%02x)", endpointAddress),
                code: kr
            )
        }
    }

    /// Pre-flight check for whether `EP 0x08` video decoder is unlocked (warm) vs locked (cold).
    /// Runs BEFORE `SetMode` or `CGVirtualDisplay` creation so a cold dock never flashes the screen.
    /// Sends `DecoderInit` + `StreamConfig` (resetting any prior Type-2/NM24 decoder mode) followed by
    /// 64 KB (`32 × 2048B`, exceeding the 48 KB USB FIFO) of `0x03 RawRect` 1-deep synchronously on `EP 0x08`:
    /// - Warm dock: drains all 64 KB in ~3 ms and returns `true`.
    /// - Cold dock: stalls/aborts once the 48 KB FIFO fills and returns `false`.
    public func probeVideoPipeWarm(timeoutMs: UInt32 = 100) throws -> Bool {
        let zeroPixels = Data(count: 64 * 8 * 4)
        var probeBlocks: [DL3DataBlock] = [
            .decoderInit(version: 0x0208),
            .streamConfig(width: 256, height: 64, strideBytes: 0x4000, pixelFormat: 1, codec4: false),
            .blitTileGroup(flags: 0, ifbAddress: 0, tileParam: 0x0200_0000),
        ]
        probeBlocks.reserveCapacity(3 + 32)
        for _ in 0..<32 {
            probeBlocks.append(.rawRect(posX: 0, posY: 0, width: 64, height: 8, pixelFormat: 1, pixels: zeroPixels))
        }
        do {
            try openVideoChannel(
                channelId: 0x00,
                sessionSeq: 2,
                epoch: 1,
                sessionFlags: 0x0000,
                timeoutMs: timeoutMs
            )
            _ = try sendRoutedVideoBlocks(probeBlocks, baseChannel: 0, timeoutMs: timeoutMs)
            return true
        } catch {
            if DisplayLinkHandoffPolicy.isColdDockTransferError(error, framesSent: 0) {
                return false
            }
            // If the DL-6950 watchdog reset USB right as the 48 KB FIFO filled during the probe,
            // treat that EP 0x08 failure as cold only once at least 16 blocks entered the FIFO.
            if let usbError = error as? MacLinkUSBError,
               case let .iokitFailure(op, code) = usbError,
               op.contains("EP 0x08"),
               (code == kIOReturnNoDevice || code == kIOReturnNotResponding),
               let sent = Self.fifoBytesSentBeforeError(in: op),
               sent >= 16 * 2080 {
                return false
            }
            throw error
        }
    }

    private static func fifoBytesSentBeforeError(in operation: String) -> Int? {
        guard let range = operation.range(of: "sent=") else { return nil }
        let suffix = operation[range.upperBound...]
        let digits = suffix.prefix { $0.isNumber }
        return Int(digits)
    }

    public struct RPCExchangeResult {
        public let request: DL3RPCMessage
        public let rawReplyPacket: DL3Packet
        public let rpcReply: DL3RPCMessage?
    }

    /// Send one 16-byte-padded DL3 RPC DATA request on EP 0x02
    /// and wait for the matching DATA reply on EP 0x84.
    public func sendRPC(
        _ builder: (UInt16) -> DL3RPCMessage,
        timeoutMs: UInt32 = 1500
    ) throws -> RPCExchangeResult {
        controlLock.lock()
        defer { controlLock.unlock() }
        let seq = nextSequence
        nextSequence &+= 1
        let req = builder(seq)
        let frame = DL3Packet.rpcDataOut(payload: req.encode(), sessionByte: _outSessionByte)
        try writeControl(frame.encode(), timeoutMs: timeoutMs)

        let startNs = DispatchTime.now().uptimeNanoseconds
        let timeoutNs = UInt64(timeoutMs) * 1_000_000
        let expectedSession = _inSessionByte
        var lastOtherPacket: DL3Packet?

        while true {
            let elapsedNs = DispatchTime.now().uptimeNanoseconds &- startNs
            guard elapsedNs < timeoutNs else { break }
            let remainingNs = timeoutNs - elapsedNs
            let remaining = Int((remainingNs + 999_999) / 1_000_000)
            let remainingMs = max(1, min(Int(timeoutMs), remaining))
            guard let raw = try readControl(maxLength: 8192, timeoutMs: UInt32(remainingMs)),
                  !raw.isEmpty else {
                continue
            }

            var offset = raw.startIndex
            while offset < raw.endIndex {
                let slice = raw[offset..<raw.endIndex]
                guard let pkt = try? DL3Packet.decode(slice) else { break }
                let advance = pkt.wireByteCount
                guard advance > 0, offset + advance <= raw.endIndex else { break }
                offset += advance

                if pkt.type == .data {
                    guard pkt.sessionByteValue == expectedSession else { continue }
                    let body = pkt.unpaddedPayload
                    if let parsed = try? DL3RPCMessage.decode(body),
                       parsed.opcode < 0x80 && parsed.sequence == req.sequence && parsed.opcode == req.opcode {
                        return RPCExchangeResult(request: req, rawReplyPacket: pkt, rpcReply: parsed)
                    }
                } else {
                    lastOtherPacket = pkt
                }
            }
        }
        if let other = lastOtherPacket {
            return RPCExchangeResult(request: req, rawReplyPacket: other, rpcReply: nil)
        }
        throw MacLinkUSBError.iokitFailure(operation: "sendRPC(timeout)", code: kIOReturnTimeout)
    }
}
