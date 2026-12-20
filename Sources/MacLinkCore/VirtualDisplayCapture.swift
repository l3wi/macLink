import CoreFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Darwin
import Dispatch
import Foundation
import IOSurface
import Metal
import ObjectiveC
import ScreenCaptureKit

/// A rectangle in 8×8 Codec 4 tile coordinates.
public struct DisplayTileRect: Equatable, Hashable {
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public struct VirtualDisplayModeSpec: Equatable {
    public var width: Int
    public var height: Int
    public var refreshRate: Double
    /// If true, width and height are logical points at 2× backing scale.
    public var hiDPI: Bool

    public init(width: Int, height: Int, refreshRate: Double, hiDPI: Bool = false) {
        self.width = width
        self.height = height
        self.refreshRate = refreshRate
        self.hiDPI = hiDPI
    }
}

public struct VirtualDisplayConfig: Equatable {
    public var width: Int
    public var height: Int
    public var refreshRate: Double
    public var hiDPI: Bool
    public var name: String
    public var physicalSizeMM: CGSize
    public var vendorID: UInt32
    public var productID: UInt32
    public var serialNumber: UInt32
    public var modes: [VirtualDisplayModeSpec]

    public init(
        width: Int, height: Int, refreshRate: Double, hiDPI: Bool, name: String,
        physicalSizeMM: CGSize, vendorID: UInt32, productID: UInt32, serialNumber: UInt32,
        modes: [VirtualDisplayModeSpec]
    ) {
        self.width = width
        self.height = height
        self.refreshRate = refreshRate
        self.hiDPI = hiDPI
        self.name = name
        self.physicalSizeMM = physicalSizeMM
        self.vendorID = vendorID
        self.productID = productID
        self.serialNumber = serialNumber
        self.modes = modes
    }

    /// Maximum backing-store pixel dimensions requested from `CGVirtualDisplayDescriptor`.
    /// Capped at 8K (`7680×4320`) so oversampled HiDPI modes remain within safe GPU limits.
    public static let maxBackingWidth = 7680
    public static let maxBackingHeight = 4320

    /// Returns whether a physical display of `(width, height)` defaults to 2× HiDPI scaling.
    public static func defaultHiDPI(width: Int, height: Int) -> Bool {
        width >= 2560 && height >= 1440 && width.isMultiple(of: 2) && height.isMultiple(of: 2)
    }

    public static func fromEDID(
        _ edid: EDIDSummary?, fallbackWidth: Int = 3440, fallbackHeight: Int = 1440,
        fallbackRefresh: Double = 60.0, preferredRefreshOverride: Double? = nil,
        hiDPIOverride: Bool? = nil, includeScaledModes: Bool = true
    ) -> VirtualDisplayConfig {
        let width = edid?.preferredWidth.flatMap { $0 > 0 ? $0 : nil } ?? fallbackWidth
        let height = edid?.preferredHeight.flatMap { $0 > 0 ? $0 : nil } ?? fallbackHeight
        let refresh = preferredRefreshOverride.flatMap { $0 > 0 ? $0 : nil }
            ?? edid?.preferredRefreshHz ?? fallbackRefresh
        // Default keeps at least a 1280×720 logical desktop at exact 2× native pixels.
        // An explicit `hiDPIOverride == true` enables HiDPI for any even display >= 1280×720.
        let canUseHiDPI = width >= 1280 && height >= 720 && width.isMultiple(of: 2) && height.isMultiple(of: 2)
        let hiDPI: Bool
        if let hiDPIOverride {
            hiDPI = hiDPIOverride && canUseHiDPI
        } else {
            hiDPI = defaultHiDPI(width: width, height: height)
        }

        let refreshRates: [Double] = refresh > 60 ? [refresh, 60] : [refresh]
        var modes: [VirtualDisplayModeSpec] = []
        func appendMode(width w: Int, height h: Int, hiDPI modeHiDPI: Bool) {
            for rate in refreshRates {
                let spec = VirtualDisplayModeSpec(width: w, height: h, refreshRate: rate, hiDPI: modeHiDPI)
                if !modes.contains(spec) {
                    modes.append(spec)
                }
            }
        }

        if hiDPI {
            let nativeHalfUsable = width / 2 >= 1280 && height / 2 >= 720
            if nativeHalfUsable {
                // Keep native 1× specs alongside the exact 2× HiDPI mode so callers and CoreGraphics
                // default to the native 2× pixel ratio (`width/2 × height/2`) while also exposing 1× native.
                appendMode(width: width, height: height, hiDPI: false)
                appendMode(width: width / 2, height: height / 2, hiDPI: true)
            } else if width * 2 <= maxBackingWidth && height * 2 <= maxBackingHeight {
                // Smaller displays (e.g. 1920×1080) forced into HiDPI default to 2× supersampled native size.
                appendMode(width: width, height: height, hiDPI: true)
            } else {
                appendMode(width: width, height: height, hiDPI: false)
            }
            if includeScaledModes {
                for scaled in scaledLogicalDimensions(nativeWidth: width, nativeHeight: height, hiDPI: true) {
                    appendMode(width: scaled.width, height: scaled.height, hiDPI: true)
                }
            }
        } else {
            appendMode(width: width, height: height, hiDPI: false)
            if includeScaledModes {
                for scaled in scaledLogicalDimensions(nativeWidth: width, nativeHeight: height, hiDPI: false) {
                    appendMode(width: scaled.width, height: scaled.height, hiDPI: false)
                }
            }
        }
        let name = edid?.monitorName.flatMap { $0.isEmpty ? nil : $0 } ?? "macLink Virtual Display"
        let vendorID: UInt32
        if let letters = edid?.manufacturer.utf8, letters.count == 3,
           letters.allSatisfy({ (65...90).contains($0) }) {
            vendorID = letters.reduce(0) { ($0 << 5) | UInt32($1 - 64) }
        } else {
            vendorID = 0x17e9
        }
        let productID = edid.map { UInt32($0.productCode) } ?? 0x6000
        let physicalSizeMM: CGSize
        if let wMM = edid?.physicalWidthMM, let hMM = edid?.physicalHeightMM, wMM > 0, hMM > 0 {
            physicalSizeMM = CGSize(width: Double(wMM), height: Double(hMM))
        } else {
            physicalSizeMM = CGSize(width: Double(width) * 25.4 / 110, height: Double(height) * 25.4 / 110)
        }
        // Use the monitor's real EDID serial so macOS WindowServer preserves Mirror/Extend,
        // arrangement, scaling, and Spaces settings across restarts (matching DisplayLink Manager).
        let serialNumber: UInt32
        if let edidSerial = edid?.serialNumber, edidSerial != 0 {
            serialNumber = edidSerial
        } else {
            serialNumber = Self.deterministicSerial(
                vendorID: vendorID, productID: productID, name: name, width: width, height: height
            )
        }
        return VirtualDisplayConfig(
            width: width, height: height, refreshRate: refresh, hiDPI: hiDPI, name: name,
            physicalSizeMM: physicalSizeMM,
            vendorID: vendorID, productID: productID,
            serialNumber: serialNumber, modes: modes
        )
    }

    /// Generates clean, deduplicated, aspect-ratio-preserving scaled resolutions for macOS
    /// System Settings → Displays (works across 16:9, 16:10, 21:9, 32:9, and custom panels).
    static func scaledLogicalDimensions(
        nativeWidth: Int,
        nativeHeight: Int,
        hiDPI: Bool
    ) -> [(width: Int, height: Int)] {
        guard nativeWidth > 0, nativeHeight > 0 else { return [] }
        let minLogicalWidth = 1280
        let minLogicalHeight = 720
        let minGap = max(140, nativeWidth / 14)

        var selected: [(width: Int, height: Int)] = []
        let anchor: (width: Int, height: Int)
        if hiDPI {
            if nativeWidth / 2 >= minLogicalWidth && nativeHeight / 2 >= minLogicalHeight {
                anchor = (nativeWidth / 2, nativeHeight / 2)
            } else {
                anchor = (nativeWidth, nativeHeight)
            }
        } else {
            anchor = (nativeWidth, nativeHeight)
        }
        selected.append(anchor)

        // Priority-ordered fractions produce standard macOS Retina sizes across common panels:
        // 4K -> 1920×1080, 2560×1440, 2880×1620, 3360×1890, 1536×864
        // UWQHD 3440×1440 -> 1720×720, 2294×960, 2580×1080, 3010×1260
        // QHD 2560×1440 -> 1280×720, 1706×960, 1920×1080, 2240×1260
        // FHD 1920×1080 -> 1920×1080, 1440×810, 1280×720
        let fractions: [Double] = hiDPI
            ? [0.75, 2.0 / 3.0, 0.625, 0.875, 0.4]
            : [0.875, 0.75, 2.0 / 3.0, 0.625, 0.5]

        func evenRounded(_ value: Int, fraction: Double) -> Int {
            max(2, Int((Double(value) * fraction / 2.0).rounded()) * 2)
        }

        for fraction in fractions {
            let scaledW = evenRounded(nativeWidth, fraction: fraction)
            let scaledH = evenRounded(nativeHeight, fraction: fraction)
            guard scaledW >= minLogicalWidth, scaledH >= minLogicalHeight else { continue }
            if hiDPI {
                guard scaledW * 2 <= maxBackingWidth, scaledH * 2 <= maxBackingHeight else { continue }
                guard scaledW < nativeWidth, scaledH < nativeHeight else { continue }
            } else {
                guard scaledW < nativeWidth, scaledH < nativeHeight else { continue }
            }
            if selected.contains(where: { abs($0.width - scaledW) < minGap }) {
                continue
            }
            selected.append((scaledW, scaledH))
        }

        // Return only the additional scaled modes (anchor is already added first by the caller),
        // ordered from smaller logical (larger UI) to larger logical (more space).
        return selected.dropFirst().sorted { $0.width < $1.width }
    }

    static func deterministicSerial(
        vendorID: UInt32, productID: UInt32, name: String, width: Int, height: Int
    ) -> UInt32 {
        var hash: UInt32 = 0x811c_9dc5
        func mix(_ byte: UInt8) {
            hash ^= UInt32(byte)
            hash &*= 0x0100_0193
        }
        func mix32(_ value: UInt32) {
            mix(UInt8(value & 0xff))
            mix(UInt8((value >> 8) & 0xff))
            mix(UInt8((value >> 16) & 0xff))
            mix(UInt8((value >> 24) & 0xff))
        }
        mix32(vendorID)
        mix32(productID)
        mix32(UInt32(truncatingIfNeeded: width))
        mix32(UInt32(truncatingIfNeeded: height))
        for b in name.utf8 { mix(b) }
        return hash == 0 ? 1 : hash
    }
}

public enum VirtualDisplayError: LocalizedError {
    case unavailableClass(String)
    case unavailableSelector(String, String)
    case incompatibleSelector(String, String)
    case noWindowServer
    case invalidConfiguration(String)
    case initializationFailed(String)
    case settingsRejected
    case notCreated
    case captureDisplayUnavailable(CGDirectDisplayID)
    case captureTransitionInProgress
    case textureCreationFailed

    public var errorDescription: String? {
        switch self {
        case .unavailableClass(let name): return "Core Graphics does not provide \(name)."
        case .unavailableSelector(let name, let selector): return "\(name) does not respond to \(selector)."
        case .incompatibleSelector(let name, let selector): return "\(name).\(selector) has an unsupported Objective-C signature."
        case .noWindowServer: return "A WindowServer session is required to create a virtual display."
        case .invalidConfiguration(let reason): return reason
        case .initializationFailed(let name): return "Core Graphics could not initialize \(name)."
        case .settingsRejected: return "Core Graphics rejected the virtual display modes."
        case .notCreated: return "The virtual display has not been created."
        case .captureDisplayUnavailable(let id): return "Display \(id) is not available to ScreenCaptureKit."
        case .captureTransitionInProgress: return "Screen capture is already starting or stopping."
        case .textureCreationFailed: return "Metal could not create a shared texture from the IOSurface."
        }
    }
}

/// Owns a virtual display for as long as its Core Graphics object is retained.
/// Call the lifecycle methods from a single owner, not concurrently.
public final class VirtualDisplayManager {
    public private(set) var displayID: CGDirectDisplayID?
    public let config: VirtualDisplayConfig
    private let serialNumber: UInt32
    private var display: NSObject?
    private var runtime: Runtime?
    private var maxPixelsWide: Int = 0
    private var maxPixelsHigh: Int = 0

    public init(config: VirtualDisplayConfig) {
        self.config = config
        serialNumber = config.serialNumber == 0
            ? VirtualDisplayConfig.deterministicSerial(
                vendorID: config.vendorID, productID: config.productID,
                name: config.name, width: config.width, height: config.height
            )
            : config.serialNumber
    }

    @discardableResult
    public func create() throws -> CGDirectDisplayID {
        if let displayID { return displayID }
        guard config.width > 0, config.height > 0,
              config.vendorID != 0, !config.name.isEmpty,
              config.physicalSizeMM.width.isFinite, config.physicalSizeMM.width > 0,
              config.physicalSizeMM.height.isFinite, config.physicalSizeMM.height > 0 else {
            throw VirtualDisplayError.invalidConfiguration("Invalid virtual display dimensions or identity.")
        }
        let requiredBacking = Self.requiredMaxBackingPixels(
            baseWidth: config.width,
            baseHeight: config.height,
            modes: config.modes,
            hiDPI: config.hiDPI
        )
        guard let maxWide = UInt32(exactly: requiredBacking.width), maxWide > 0,
              let maxHigh = UInt32(exactly: requiredBacking.height), maxHigh > 0 else {
            throw VirtualDisplayError.invalidConfiguration("Invalid virtual display backing dimensions.")
        }
        guard CGSessionCopyCurrentDictionary() != nil, CGMainDisplayID() != kCGNullDirectDisplay else {
            throw VirtualDisplayError.noWindowServer
        }

        let runtime = try Runtime()
        let descriptor = try Runtime.initialize(runtime.descriptor)
        try Runtime.setObject(config.name as NSString, on: descriptor, selector: "setName:")
        try Runtime.setObject(DispatchQueue.main, on: descriptor, selector: "setQueue:")
        try Runtime.setUInt32(maxWide, on: descriptor, selector: "setMaxPixelsWide:")
        try Runtime.setUInt32(maxHigh, on: descriptor, selector: "setMaxPixelsHigh:")
        try Runtime.setUInt32(config.vendorID, on: descriptor, selector: "setVendorID:")
        try Runtime.setUInt32(config.productID, on: descriptor, selector: "setProductID:")
        try Runtime.setUInt32(serialNumber, on: descriptor, selector: "setSerialNum:")
        try Runtime.setSize(config.physicalSizeMM, on: descriptor)
        try Runtime.setPoint(CGPoint(x: 0.64, y: 0.33), on: descriptor, selector: "setRedPrimary:")
        try Runtime.setPoint(CGPoint(x: 0.30, y: 0.60), on: descriptor, selector: "setGreenPrimary:")
        try Runtime.setPoint(CGPoint(x: 0.15, y: 0.06), on: descriptor, selector: "setBluePrimary:")
        try Runtime.setPoint(CGPoint(x: 0.3127, y: 0.3290), on: descriptor, selector: "setWhitePoint:")
        let settings = try makeSettings(
            config.modes,
            hiDPI: config.hiDPI,
            runtime: runtime,
            limitW: requiredBacking.width,
            limitH: requiredBacking.height
        )
        let display = try Runtime.initializeDisplay(runtime.display, descriptor: descriptor)
        try Runtime.apply(settings, to: display)
        let id = try Runtime.displayID(of: display)
        guard id != kCGNullDirectDisplay else {
            throw VirtualDisplayError.initializationFailed("CGVirtualDisplay")
        }
        self.runtime = runtime
        self.display = display
        self.maxPixelsWide = requiredBacking.width
        self.maxPixelsHigh = requiredBacking.height
        displayID = id
        return id
    }

    public func applyModes(_ modes: [VirtualDisplayModeSpec], hiDPI: Bool) throws {
        guard let display, let runtime else { throw VirtualDisplayError.notCreated }
        try Runtime.apply(
            makeSettings(
                modes,
                hiDPI: hiDPI,
                runtime: runtime,
                limitW: max(config.width, maxPixelsWide),
                limitH: max(config.height, maxPixelsHigh)
            ),
            to: display
        )
    }

    public func destroy() {
        displayID = nil
        display = nil
        runtime = nil
        maxPixelsWide = 0
        maxPixelsHigh = 0
    }

    static func requiredMaxBackingPixels(
        baseWidth: Int,
        baseHeight: Int,
        modes: [VirtualDisplayModeSpec],
        hiDPI: Bool
    ) -> (width: Int, height: Int) {
        var maxW = baseWidth
        var maxH = baseHeight
        for mode in modes where hiDPI || !mode.hiDPI {
            guard mode.width > 0, mode.height > 0 else { continue }
            let backingW: Int
            let backingH: Int
            if hiDPI && mode.hiDPI {
                let (w2, wOverflow) = mode.width.multipliedReportingOverflow(by: 2)
                let (h2, hOverflow) = mode.height.multipliedReportingOverflow(by: 2)
                guard !wOverflow, !hOverflow else { continue }
                backingW = w2
                backingH = h2
            } else {
                backingW = mode.width
                backingH = mode.height
            }
            if backingW <= VirtualDisplayConfig.maxBackingWidth && backingH <= VirtualDisplayConfig.maxBackingHeight {
                maxW = max(maxW, backingW)
                maxH = max(maxH, backingH)
            }
        }
        return (width: maxW, height: maxH)
    }

    private func makeSettings(
        _ modes: [VirtualDisplayModeSpec],
        hiDPI: Bool,
        runtime: Runtime,
        limitW: Int,
        limitH: Int
    ) throws -> NSObject {
        var nativeModes: [NSObject] = []
        var included: [VirtualDisplayModeSpec] = []
        for mode in modes where hiDPI || !mode.hiDPI {
            let scale = hiDPI && !mode.hiDPI ? 2 : 1
            let backingScale = (hiDPI && mode.hiDPI) ? 2 : 1
            guard mode.width > 0, mode.height > 0,
                  mode.width <= limitW / backingScale, mode.height <= limitH / backingScale,
                  mode.width.isMultiple(of: scale), mode.height.isMultiple(of: scale),
                  mode.refreshRate.isFinite, mode.refreshRate > 0 else {
                throw VirtualDisplayError.invalidConfiguration("A virtual display mode has invalid dimensions or refresh rate.")
            }
            // hiDPI applies to the entire settings object. Supply logical dimensions in that case.
            let spec = VirtualDisplayModeSpec(
                width: mode.width / scale, height: mode.height / scale, refreshRate: mode.refreshRate, hiDPI: hiDPI
            )
            if !included.contains(spec) {
                included.append(spec)
                nativeModes.append(try Runtime.initializeMode(runtime.mode, spec: spec))
            }
        }
        guard !nativeModes.isEmpty else {
            throw VirtualDisplayError.invalidConfiguration("At least one virtual display mode is required.")
        }
        let settings = try Runtime.initialize(runtime.settings)
        try Runtime.setUInt32(hiDPI ? 1 : 0, on: settings, selector: "setHiDPI:")
        try Runtime.setObject(nativeModes as NSArray, on: settings, selector: "setModes:")
        return settings
    }

    /// Signatures match the Core Graphics declarations recorded in Chromium's
    /// `ui/display/mac/test/virtual_display_util_mac.mm`. Reject ABI changes before calling an IMP.
    private struct Runtime {
        let descriptor: NSObject.Type
        let settings: NSObject.Type
        let mode: NSObject.Type
        let display: NSObject.Type

        init() throws {
            descriptor = try Self.resolve("CGVirtualDisplayDescriptor")
            settings = try Self.resolve("CGVirtualDisplaySettings")
            mode = try Self.resolve("CGVirtualDisplayMode")
            display = try Self.resolve("CGVirtualDisplay")
        }

        private static func resolve(_ name: String) throws -> NSObject.Type {
            guard let type = NSClassFromString(name) as? NSObject.Type else {
                throw VirtualDisplayError.unavailableClass(name)
            }
            return type
        }

        private static func check(_ method: Method, name: String, selector: Selector, returns: String, arguments: [String]) throws {
            func encoding(_ pointer: UnsafeMutablePointer<CChar>?) -> String? {
                guard let pointer else { return nil }
                defer { free(pointer) }
                return String(cString: pointer)
            }
            guard method_getNumberOfArguments(method) == arguments.count + 2,
                  encoding(method_copyReturnType(method)) == returns,
                  arguments.enumerated().allSatisfy({ encoding(method_copyArgumentType(method, UInt32($0.offset + 2))) == $0.element }) else {
                throw VirtualDisplayError.incompatibleSelector(name, NSStringFromSelector(selector))
            }
        }

        private static func initialize(
            _ type: NSObject.Type, selector: Selector, arguments: [String],
            call: (IMP, UnsafeMutableRawPointer, Selector) -> Unmanaged<NSObject>?
        ) throws -> NSObject {
            let name = NSStringFromClass(type)
            let alloc = NSSelectorFromString("alloc")
            guard class_respondsToSelector(object_getClass(type), alloc),
                  let allocator = class_getClassMethod(type, alloc) else {
                throw VirtualDisplayError.unavailableSelector(name, "alloc")
            }
            guard type.instancesRespond(to: selector), let initializer = class_getInstanceMethod(type, selector) else {
                throw VirtualDisplayError.unavailableSelector(name, NSStringFromSelector(selector))
            }
            try check(allocator, name: name, selector: alloc, returns: "@", arguments: [])
            try check(initializer, name: name, selector: selector, returns: "@", arguments: arguments)
            typealias Allocate = @convention(c) (AnyClass, Selector) -> Unmanaged<NSObject>?
            let allocate = unsafeBitCast(method_getImplementation(allocator), to: Allocate.self)
            // alloc returns +1; the ObjC init method consumes that reference and returns +1 or nil.
            guard let object = allocate(type, alloc),
                  let initialized = call(method_getImplementation(initializer), object.toOpaque(), selector) else {
                throw VirtualDisplayError.initializationFailed(name)
            }
            return initialized.takeRetainedValue()
        }

        static func initialize(_ type: NSObject.Type) throws -> NSObject {
            try initialize(type, selector: NSSelectorFromString("init"), arguments: []) { imp, object, selector in
                typealias Initialize = @convention(c) (UnsafeMutableRawPointer, Selector) -> Unmanaged<NSObject>?
                return unsafeBitCast(imp, to: Initialize.self)(object, selector)
            }
        }

        static func initializeDisplay(_ type: NSObject.Type, descriptor: NSObject) throws -> NSObject {
            try initialize(type, selector: NSSelectorFromString("initWithDescriptor:"), arguments: ["@"]) { imp, object, selector in
                typealias Initialize = @convention(c) (UnsafeMutableRawPointer, Selector, NSObject) -> Unmanaged<NSObject>?
                return unsafeBitCast(imp, to: Initialize.self)(object, selector, descriptor)
            }
        }

        static func initializeMode(_ type: NSObject.Type, spec: VirtualDisplayModeSpec) throws -> NSObject {
            try initialize(type, selector: NSSelectorFromString("initWithWidth:height:refreshRate:"), arguments: ["I", "I", "d"]) { imp, object, selector in
                typealias Initialize = @convention(c) (UnsafeMutableRawPointer, Selector, UInt32, UInt32, Double) -> Unmanaged<NSObject>?
                return unsafeBitCast(imp, to: Initialize.self)(object, selector, UInt32(spec.width), UInt32(spec.height), spec.refreshRate)
            }
        }

        private static func instanceMethod(_ object: NSObject, _ selector: Selector) throws -> Method {
            let type = type(of: object)
            guard object.responds(to: selector), let method = class_getInstanceMethod(type, selector) else {
                throw VirtualDisplayError.unavailableSelector(NSStringFromClass(type), NSStringFromSelector(selector))
            }
            return method
        }

        private static func checkedIMP(_ object: NSObject, _ selector: Selector, returns: String, arguments: [String]) throws -> IMP {
            let method = try instanceMethod(object, selector)
            try check(method, name: NSStringFromClass(type(of: object)), selector: selector, returns: returns, arguments: arguments)
            return method_getImplementation(method)
        }

        static func setObject(_ value: AnyObject, on object: NSObject, selector name: String) throws {
            let selector = NSSelectorFromString(name)
            typealias Set = @convention(c) (NSObject, Selector, AnyObject) -> Void
            let imp = try checkedIMP(object, selector, returns: "v", arguments: ["@"])
            unsafeBitCast(imp, to: Set.self)(object, selector, value)
        }

        static func setUInt32(_ value: UInt32, on object: NSObject, selector name: String) throws {
            let selector = NSSelectorFromString(name)
            typealias Set = @convention(c) (NSObject, Selector, UInt32) -> Void
            let imp = try checkedIMP(object, selector, returns: "v", arguments: ["I"])
            unsafeBitCast(imp, to: Set.self)(object, selector, value)
        }

        static func setSize(_ value: CGSize, on object: NSObject) throws {
            let selector = NSSelectorFromString("setSizeInMillimeters:")
            typealias Set = @convention(c) (NSObject, Selector, CGSize) -> Void
            let imp = try checkedIMP(object, selector, returns: "v", arguments: ["{CGSize=dd}"])
            unsafeBitCast(imp, to: Set.self)(object, selector, value)
        }

        static func setPoint(_ value: CGPoint, on object: NSObject, selector name: String) throws {
            let selector = NSSelectorFromString(name)
            typealias Set = @convention(c) (NSObject, Selector, CGPoint) -> Void
            let imp = try checkedIMP(object, selector, returns: "v", arguments: ["{CGPoint=dd}"])
            unsafeBitCast(imp, to: Set.self)(object, selector, value)
        }

        static func apply(_ settings: NSObject, to display: NSObject) throws {
            let selector = NSSelectorFromString("applySettings:")
            #if arch(x86_64)
            typealias Apply = @convention(c) (NSObject, Selector, NSObject) -> Int8
            let imp = try checkedIMP(display, selector, returns: "c", arguments: ["@"])
            let accepted = unsafeBitCast(imp, to: Apply.self)(display, selector, settings) != 0
            #else
            typealias Apply = @convention(c) (NSObject, Selector, NSObject) -> Bool
            let imp = try checkedIMP(display, selector, returns: "B", arguments: ["@"])
            let accepted = unsafeBitCast(imp, to: Apply.self)(display, selector, settings)
            #endif
            guard accepted else { throw VirtualDisplayError.settingsRejected }
        }

        static func displayID(of display: NSObject) throws -> CGDirectDisplayID {
            let selector = NSSelectorFromString("displayID")
            typealias Get = @convention(c) (NSObject, Selector) -> CGDirectDisplayID
            let imp = try checkedIMP(display, selector, returns: "I", arguments: [])
            return unsafeBitCast(imp, to: Get.self)(display, selector)
        }
    }
}

public enum DirtyRectTilePlanner {
    /// Produces disjoint rectangles covering exactly the dirty tiles. The default
    /// group bounds are a first pass; entropy-coded sizes still need checking downstream.
    public static func planTileRects(
        dirtyRects: [CGRect], frameWidth: Int, frameHeight: Int,
        maxGroupWidthTiles: Int = 16, maxGroupHeightTiles: Int = 8
    ) -> [DisplayTileRect] {
        guard frameWidth > 0, frameHeight > 0, maxGroupWidthTiles > 0, maxGroupHeightTiles > 0 else { return [] }
        let columns = (frameWidth - 1) / 8 + 1
        let rows = (frameHeight - 1) / 8 + 1
        var result: [DisplayTileRect] = []
        if dirtyRects.isEmpty {
            var y = 0
            while y < rows {
                let height = min(maxGroupHeightTiles, rows - y)
                var x = 0
                while x < columns {
                    let width = min(maxGroupWidthTiles, columns - x)
                    result.append(DisplayTileRect(x: x, y: y, width: width, height: height))
                    x += width
                }
                y += height
            }
            return result
        }

        var spansByRow: [Int: [Range<Int>]] = [:]
        for rect in dirtyRects where !rect.isEmpty {
            guard rect.minX.isFinite, rect.minY.isFinite, rect.maxX.isFinite, rect.maxY.isFinite else { continue }
            let left = max(0, rect.minX)
            let top = max(0, rect.minY)
            let right = min(CGFloat(frameWidth), rect.maxX)
            let bottom = min(CGFloat(frameHeight), rect.maxY)
            guard left < right, top < bottom else { continue }
            let x = Int((left / 8).rounded(.down))
            let endX = min(columns, Int((right / 8).rounded(.up)))
            let y = Int((top / 8).rounded(.down))
            let endY = min(rows, Int((bottom / 8).rounded(.up)))
            guard x < endX, y < endY else { continue }
            for row in y..<endY { spansByRow[row, default: []].append(x..<endX) }
        }

        // Union intervals in each tile row; extend identical spans on consecutive rows.
        var lastGroup: [Range<Int>: Int] = [:]
        func appendSpan(_ span: Range<Int>, row: Int) {
            var x = span.lowerBound
            while x < span.upperBound {
                let width = min(maxGroupWidthTiles, span.upperBound - x)
                let chunk = x..<(x + width)
                if let index = lastGroup[chunk],
                   result[index].y + result[index].height == row, result[index].height < maxGroupHeightTiles {
                    result[index].height += 1
                } else {
                    lastGroup[chunk] = result.count
                    result.append(DisplayTileRect(x: x, y: row, width: width, height: 1))
                }
                x += width
            }
        }
        for row in spansByRow.keys.sorted() {
            guard let spans = spansByRow[row]?.sorted(by: { $0.lowerBound < $1.lowerBound }),
                  var merged = spans.first else { continue }
            for span in spans.dropFirst() {
                if span.lowerBound <= merged.upperBound {
                    merged = merged.lowerBound..<max(merged.upperBound, span.upperBound)
                } else {
                    appendSpan(merged, row: row)
                    merged = span
                }
            }
            appendSpan(merged, row: row)
        }
        return result
    }
}

public enum ZeroCopyTextureWrapper {
    public static func wrapIOSurface(
        _ surface: IOSurfaceRef, device: MTLDevice, pixelFormat: MTLPixelFormat = .bgra8Unorm
    ) throws -> MTLTexture {
        let isPlanar = IOSurfaceGetPlaneCount(surface) > 0
        let width = isPlanar ? IOSurfaceGetWidthOfPlane(surface, 0) : IOSurfaceGetWidth(surface)
        let height = isPlanar ? IOSurfaceGetHeightOfPlane(surface, 0) : IOSurfaceGetHeight(surface)
        guard width > 0, height > 0 else { throw VirtualDisplayError.textureCreationFailed }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pixelFormat, width: width, height: height, mipmapped: false
        )
        descriptor.storageMode = device.hasUnifiedMemory ? .shared : .managed
        descriptor.usage = [.shaderRead]
        guard let texture = device.makeTexture(descriptor: descriptor, iosurface: surface, plane: 0) else {
            throw VirtualDisplayError.textureCreationFailed
        }
        return texture
    }
}

public struct CapturedDisplayFrame {
    public let texture: MTLTexture
    public let width: Int
    public let height: Int
    /// Dirty rectangles in texture pixels. Empty means a full frame refresh when `forceFullFrame`
    /// is true, or an explicit zero-damage frame when `forceFullFrame` is false.
    public let dirtyRects: [CGRect]
    public let forceFullFrame: Bool
    public let frameNumber: UInt64
    public let timestampNs: UInt64
    // Keep pooled capture storage leased until the consumer finishes with this frame.
    private let pixelBuffer: CVPixelBuffer?

    public init(
        texture: MTLTexture, width: Int, height: Int, dirtyRects: [CGRect],
        frameNumber: UInt64, timestampNs: UInt64, forceFullFrame: Bool? = nil
    ) {
        self.init(
            texture: texture, width: width, height: height, dirtyRects: dirtyRects,
            forceFullFrame: forceFullFrame ?? dirtyRects.isEmpty,
            frameNumber: frameNumber, timestampNs: timestampNs, pixelBuffer: nil
        )
    }

    fileprivate init(
        texture: MTLTexture, width: Int, height: Int, dirtyRects: [CGRect],
        forceFullFrame: Bool,
        frameNumber: UInt64, timestampNs: UInt64, pixelBuffer: CVPixelBuffer?
    ) {
        self.texture = texture
        self.width = width
        self.height = height
        self.dirtyRects = dirtyRects
        self.forceFullFrame = forceFullFrame
        self.frameNumber = frameNumber
        self.timestampNs = timestampNs
        self.pixelBuffer = pixelBuffer
    }
}

public final class ZeroCopyScreenCapture {
    private final class Session {
        enum Phase { case starting, running, stopping }
        let output: Output
        var phase = Phase.starting
        var stream: SCStream?
        var stopError: Error?

        init(capture: ZeroCopyScreenCapture) {
            output = Output(capture: capture)
        }
    }

    private let displayID: CGDirectDisplayID
    private let device: MTLDevice
    private let fps: Int
    private let showsCursor: Bool
    private let targetPixelWidth: Int?
    private let targetPixelHeight: Int?
    private let onError: ((Error) -> Void)?
    private let onFrame: (CapturedDisplayFrame) -> Void
    private let sampleQueue = DispatchQueue(
        label: "maclink.screen-capture",
        qos: .userInteractive,
        autoreleaseFrequency: .workItem
    )
    private let lock = NSLock()
    private var session: Session?

    /// `onFrame` runs on a serial sample queue. Retain the frame (not just the texture)
    /// until all CPU and GPU reads complete. Hide the cursor only when offloading it to the dock.
    /// `onError` reports unexpected stops on the stream's delegate queue.
    public init(
        displayID: CGDirectDisplayID, device: MTLDevice, fps: Int = 60, showsCursor: Bool = true,
        targetPixelWidth: Int? = nil, targetPixelHeight: Int? = nil,
        onError: ((Error) -> Void)? = nil,
        onFrame: @escaping (CapturedDisplayFrame) -> Void
    ) {
        self.displayID = displayID
        self.device = device
        self.fps = fps
        self.showsCursor = showsCursor
        self.targetPixelWidth = targetPixelWidth
        self.targetPixelHeight = targetPixelHeight
        self.onError = onError
        self.onFrame = onFrame
    }

    public func start() async throws {
        guard let timescale = Int32(exactly: fps), timescale > 0 else {
            throw VirtualDisplayError.invalidConfiguration("Screen capture FPS must be a positive 32-bit integer.")
        }
        let pending = try lock.withLock { () throws -> Session? in
            if let session {
                guard session.phase == .running else { throw VirtualDisplayError.captureTransitionInProgress }
                return nil
            }
            let pending = Session(capture: self)
            session = pending
            return pending
        }
        guard let pending else { return }

        do {
            var matchedDisplay: SCDisplay?
            for attempt in 0..<5 {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                let primaryID = CGDisplayPrimaryDisplay(displayID)
                if let found = content.displays.first(where: { $0.displayID == displayID })
                    ?? content.displays.first(where: { $0.displayID == primaryID }) {
                    matchedDisplay = found
                    break
                }
                if attempt < 4 {
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
            }
            guard let display = matchedDisplay else {
                throw VirtualDisplayError.captureDisplayUnavailable(displayID)
            }
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let configuration = SCStreamConfiguration()
            let mode = CGDisplayCopyDisplayMode(displayID)
            let defaultWidth = mode?.pixelWidth ?? display.width
            let defaultHeight = mode?.pixelHeight ?? display.height
            configuration.width = targetPixelWidth.flatMap { $0 > 0 ? $0 : nil } ?? defaultWidth
            configuration.height = targetPixelHeight.flatMap { $0 > 0 ? $0 : nil } ?? defaultHeight
            configuration.pixelFormat = kCVPixelFormatType_32BGRA
            // 5% headroom prevents WindowServer vsync beat-frequency frame drops at 100 Hz.
            let (scaledTimescale, overflow) = timescale.multipliedReportingOverflow(by: 1000)
            configuration.minimumFrameInterval = overflow
                ? CMTime(value: 1, timescale: timescale)
                : CMTime(value: 950, timescale: scaledTimescale)
            configuration.queueDepth = 3
            configuration.showsCursor = showsCursor

            let stream = SCStream(filter: filter, configuration: configuration, delegate: pending.output)
            try stream.addStreamOutput(pending.output, type: .screen, sampleHandlerQueue: sampleQueue)
            lock.withLock { pending.stream = stream }
            try await stream.startCapture()
            try lock.withLock {
                if let error = pending.stopError { throw error }
                pending.phase = .running
            }
        } catch {
            lock.withLock { session = nil }
            throw error
        }
    }

    public func stop() async throws {
        let stopping = try lock.withLock { () throws -> (SCStream, Output)? in
            guard let session else { return nil }
            guard session.phase == .running else { throw VirtualDisplayError.captureTransitionInProgress }
            session.phase = .stopping
            guard let stream = session.stream else { return nil }
            return (stream, session.output)
        }
        guard let (stoppingStream, stoppingOutput) = stopping else { return }
        var stopFailure: Error?
        do {
            try await stoppingStream.stopCapture()
        } catch {
            stopFailure = error
        }
        // Always drain sampleQueue (even when stopCapture throws) so no callback holds a frame after stop().
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            sampleQueue.async {
                stoppingOutput.clearTextureCache()
                continuation.resume()
            }
        }
        if let stopFailure {
            lock.withLock {
                if let session, session.stopError == nil {
                    session.phase = .running
                } else {
                    session = nil
                }
            }
            throw stopFailure
        }
        lock.withLock { session = nil }
    }

    /// Parses `SCStreamFrameInfo.dirtyRects` directly via `CFArray`/`CFDictionary` without bridging
    /// each rect dictionary through Swift `[String: Any]`.
    /// - Returns: `nil` when metadata is missing or unreadable (caller should force a full frame),
    ///   or `[]` when WindowServer explicitly reported an empty dirty-rect list (zero-damage frame).
    internal static func parseDirtyRects(from attachment: Any?) -> [CGRect]? {
        guard let attachment else { return nil }
        let cfObj = attachment as AnyObject
        if CFGetTypeID(cfObj) == CFArrayGetTypeID() {
            let cfArray = cfObj as! CFArray
            let count = CFArrayGetCount(cfArray)
            var rects: [CGRect] = []
            rects.reserveCapacity(count)
            let dictTypeID = CFDictionaryGetTypeID()
            for index in 0..<count {
                guard let rawPtr = CFArrayGetValueAtIndex(cfArray, index) else { return nil }
                let element = Unmanaged<AnyObject>.fromOpaque(rawPtr).takeUnretainedValue()
                if CFGetTypeID(element) == dictTypeID {
                    guard let rect = CGRect(dictionaryRepresentation: element as! CFDictionary) else { return nil }
                    rects.append(rect)
                } else if let boxed = element as? NSValue {
                    guard String(cString: boxed.objCType) == Output.boxedRectType else { return nil }
                    rects.append(boxed.rectValue)
                } else if let rect = element as? CGRect {
                    rects.append(rect)
                } else {
                    return nil
                }
            }
            return rects
        }
        guard let values = attachment as? [Any] else { return nil }
        var rects: [CGRect] = []
        rects.reserveCapacity(values.count)
        let dictTypeID = CFDictionaryGetTypeID()
        for value in values {
            let obj = value as AnyObject
            if CFGetTypeID(obj) == dictTypeID {
                guard let rect = CGRect(dictionaryRepresentation: obj as! CFDictionary) else { return nil }
                rects.append(rect)
            } else if let boxed = value as? NSValue {
                guard String(cString: boxed.objCType) == Output.boxedRectType else { return nil }
                rects.append(boxed.rectValue)
            } else if let rect = value as? CGRect {
                rects.append(rect)
            } else {
                return nil
            }
        }
        return rects
    }

    private final class Output: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
        private weak var capture: ZeroCopyScreenCapture?
        // Only accessed on the stream's serial sample queue.
        private var frameNumber: UInt64 = 0
        private var needsFullFrame = true
        private var consecutiveWrapFailures = 0
        private var textureCache: [IOSurfaceID: MTLTexture] = [:]
        private var textureCacheOrder: [IOSurfaceID] = []
        private static let maxTextureCacheEntries = 8
        private static let maxConsecutiveWrapFailures = 10
        private static let statusKey: CFString = SCStreamFrameInfo.status.rawValue as CFString
        private static let dirtyRectsKey: CFString = SCStreamFrameInfo.dirtyRects.rawValue as CFString
        static let boxedRectType = String(cString: NSValue(rect: .zero).objCType)

        init(capture: ZeroCopyScreenCapture) {
            self.capture = capture
        }

        func clearTextureCache() {
            textureCache.removeAll(keepingCapacity: false)
            textureCacheOrder.removeAll(keepingCapacity: false)
        }

        private func cachedOrWrappedTexture(for surface: IOSurfaceRef, device: MTLDevice) throws -> MTLTexture {
            let isPlanar = IOSurfaceGetPlaneCount(surface) > 0
            let width = isPlanar ? IOSurfaceGetWidthOfPlane(surface, 0) : IOSurfaceGetWidth(surface)
            let height = isPlanar ? IOSurfaceGetHeightOfPlane(surface, 0) : IOSurfaceGetHeight(surface)
            let surfaceID = IOSurfaceGetID(surface)
            if surfaceID != 0,
               let cached = textureCache[surfaceID],
               cached.width == width,
               cached.height == height {
                return cached
            }
            let texture = try ZeroCopyTextureWrapper.wrapIOSurface(surface, device: device)
            if surfaceID != 0 {
                if textureCache[surfaceID] == nil {
                    if textureCacheOrder.count >= Self.maxTextureCacheEntries {
                        let evicted = textureCacheOrder.removeFirst()
                        textureCache.removeValue(forKey: evicted)
                    }
                    textureCacheOrder.append(surfaceID)
                }
                textureCache[surfaceID] = texture
            }
            return texture
        }

        func stream(_ stream: SCStream, didStopWithError error: Error) {
            guard let capture else { return }
            capture.sampleQueue.async { [weak self] in
                self?.clearTextureCache()
            }
            let reportError = capture.lock.withLock {
                guard let session = capture.session, session.stream === stream else { return false }
                guard session.phase == .running else {
                    session.stopError = error
                    return false
                }
                capture.session = nil
                return true
            }
            if reportError { capture.onError?(error) }
        }

        func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
            guard type == .screen, let capture else { return }
            guard capture.lock.withLock({
                guard let session = capture.session, session.stream === stream else { return false }
                return session.phase != .stopping && session.stopError == nil
            }), sampleBuffer.isValid,
                  let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false),
                  CFArrayGetCount(attachmentsArray) > 0,
                  let firstAttachmentPtr = CFArrayGetValueAtIndex(attachmentsArray, 0) else {
                needsFullFrame = true
                return
            }
            let firstAttachmentObj = Unmanaged<AnyObject>.fromOpaque(firstAttachmentPtr).takeUnretainedValue()
            guard CFGetTypeID(firstAttachmentObj) == CFDictionaryGetTypeID() else {
                needsFullFrame = true
                return
            }
            let attachmentDict = firstAttachmentObj as! CFDictionary
            guard let rawStatusPtr = CFDictionaryGetValue(
                attachmentDict,
                Unmanaged.passUnretained(Self.statusKey).toOpaque()
            ),
            let statusNumber = Unmanaged<AnyObject>.fromOpaque(rawStatusPtr).takeUnretainedValue() as? NSNumber else {
                needsFullFrame = true
                return
            }
            let status = statusNumber.intValue
            // Only read fully composited frames; `.started` can expose mid-composition IOSurface state.
            guard status == SCFrameStatus.complete.rawValue else {
                if status != SCFrameStatus.idle.rawValue { needsFullFrame = true }
                return
            }

            guard let pixelBuffer = sampleBuffer.imageBuffer,
                  let surface = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue() else {
                needsFullFrame = true
                return
            }

            let dirtyRects: [CGRect]
            let forceFullFrame: Bool
            if needsFullFrame {
                dirtyRects = []
                forceFullFrame = true
            } else {
                let dirtyAttachment: Any? = CFDictionaryGetValue(
                    attachmentDict,
                    Unmanaged.passUnretained(Self.dirtyRectsKey).toOpaque()
                ).map { Unmanaged<AnyObject>.fromOpaque($0).takeUnretainedValue() }
                if let parsed = ZeroCopyScreenCapture.parseDirtyRects(from: dirtyAttachment) {
                    dirtyRects = parsed
                    forceFullFrame = false
                } else {
                    dirtyRects = []
                    forceFullFrame = true
                }
            }
            // Skip explicit zero-damage frames before wrapping/enqueueing so they never trigger full-screen encodes.
            if !forceFullFrame && dirtyRects.isEmpty {
                return
            }

            let texture: MTLTexture
            do {
                texture = try cachedOrWrappedTexture(for: surface, device: capture.device)
                consecutiveWrapFailures = 0
            } catch {
                needsFullFrame = true
                consecutiveWrapFailures += 1
                if consecutiveWrapFailures == Self.maxConsecutiveWrapFailures {
                    capture.onError?(error)
                }
                return
            }
            needsFullFrame = false
            let timestamp = CMTimeConvertScale(sampleBuffer.presentationTimeStamp, timescale: 1_000_000_000, method: .roundTowardZero)
            let timestampNs = timestamp.isNumeric && timestamp.value >= 0
                ? UInt64(timestamp.value) : DispatchTime.now().uptimeNanoseconds
            frameNumber &+= 1
            capture.onFrame(CapturedDisplayFrame(
                texture: texture, width: texture.width, height: texture.height,
                dirtyRects: dirtyRects, forceFullFrame: forceFullFrame,
                frameNumber: frameNumber, timestampNs: timestampNs, pixelBuffer: pixelBuffer
            ))
        }
    }
}
