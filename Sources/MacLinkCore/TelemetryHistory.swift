import Foundation

/// One 1-second telemetry snapshot captured from the active display pipeline.
public struct TelemetrySample: Equatable, Sendable {
    public let fps: Double
    public let megabytesPerSecond: Double
    public let encodeMs: Double
    public let usbMs: Double
    public let framesDropped: Int
    public let totalBytesSent: Int

    public init(
        fps: Double,
        megabytesPerSecond: Double,
        encodeMs: Double,
        usbMs: Double,
        framesDropped: Int,
        totalBytesSent: Int
    ) {
        self.fps = Self.sanitize(fps)
        self.megabytesPerSecond = Self.sanitize(megabytesPerSecond)
        self.encodeMs = Self.sanitize(encodeMs)
        self.usbMs = Self.sanitize(usbMs)
        self.framesDropped = max(0, framesDropped)
        self.totalBytesSent = max(0, totalBytesSent)
    }

    private static func sanitize(_ value: Double) -> Double {
        value.isFinite && value > 0 ? value : 0
    }
}

/// Fixed-capacity rolling history of 1 Hz telemetry samples (default 30 seconds).
public struct TelemetryHistory: Equatable, Sendable {
    public let capacity: Int
    public private(set) var samples: [TelemetrySample] = []

    public init(capacity: Int = 30) {
        precondition(capacity > 0, "TelemetryHistory capacity must be positive")
        self.capacity = capacity
        samples.reserveCapacity(capacity)
    }

    public var latest: TelemetrySample? { samples.last }

    public mutating func append(_ sample: TelemetrySample) {
        if samples.count >= capacity {
            samples.removeFirst(samples.count - capacity + 1)
        }
        samples.append(sample)
    }

    public mutating func reset() {
        samples.removeAll(keepingCapacity: true)
    }

    /// Picks a clean, stable 1-2-5 upper axis bound >= `max(maxValue, minimum)`.
    public static func niceAxisUpperBound(maxValue: Double, minimum: Double) -> Double {
        let floorMin = minimum.isFinite && minimum > 0 ? minimum : 1.0
        let target = max(floorMin, maxValue.isFinite && maxValue > 0 ? maxValue : floorMin)
        let exponent = floor(log10(target))
        let magnitude = pow(10.0, exponent)
        let normalized = target / magnitude
        let step: Double
        if normalized <= 1.0 {
            step = 1.0
        } else if normalized <= 1.5 {
            step = 1.5
        } else if normalized <= 2.0 {
            step = 2.0
        } else if normalized <= 3.0 {
            step = 3.0
        } else if normalized <= 4.0 {
            step = 4.0
        } else if normalized <= 5.0 {
            step = 5.0
        } else if normalized <= 6.0 {
            step = 6.0
        } else if normalized <= 8.0 {
            step = 8.0
        } else {
            step = 10.0
        }
        return step * magnitude
    }

    /// Formats a cumulative byte count into a compact human-readable label.
    public static func formatBytes(_ bytes: Int) -> String {
        let clamped = Double(max(0, bytes))
        let gb = 1024.0 * 1024.0 * 1024.0
        let mb = 1024.0 * 1024.0
        let kb = 1024.0
        if clamped >= gb {
            return String(format: "%.2f GB", clamped / gb)
        } else if clamped >= mb {
            return String(format: "%.1f MB", clamped / mb)
        } else if clamped >= kb {
            return String(format: "%.0f KB", clamped / kb)
        }
        return "\(max(0, bytes)) B"
    }
}
