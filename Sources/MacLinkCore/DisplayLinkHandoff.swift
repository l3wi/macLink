import Foundation
import IOKit
import IOKit.usb

/// Pure, testable decision logic for smart cold-dock / warm-dock handoff with DisplayLink Manager.
public enum DisplayLinkHandoffPolicy {
    public static let bundleIdentifier = "com.displaylink.DisplayLinkUserAgent"
    public static let defaultApplicationPath = "/Applications/DisplayLink Manager.app"
    public static let defaultWarmDuration: TimeInterval = 4.0

    private static let kUSBTransactionTimeout: kern_return_t = Int32(bitPattern: 0xe000_4051)
    private static let kUSBPipeStalled: kern_return_t = Int32(bitPattern: 0xe000_404f)

    /// Returns true when the IOKit exclusive-owner string identifies DisplayLink Manager.
    public static func isDisplayLinkOwner(_ owner: String?) -> Bool {
        guard let owner, !owner.isEmpty else { return false }
        return owner.localizedCaseInsensitiveContains("DisplayLink")
    }

    /// Returns true when a transfer error matches the signature of a cold-powered DL-6950
    /// whose video bulk pipe (`EP 0x08`) stops draining at the 48 KB USB FIFO on Frame 1
    /// (`framesSent == 0`) because DisplayLink's one-time cold-boot handshake has not run yet.
    public static func isColdDockTransferError(_ error: Error, framesSent: Int) -> Bool {
        guard framesSent == 0 else { return false }
        guard let usbError = error as? MacLinkUSBError,
              case let .iokitFailure(operation, code) = usbError else {
            return false
        }
        guard operation.contains("EP 0x08") else { return false }
        switch code {
        case kIOReturnAborted, kIOReturnTimeout, kUSBTransactionTimeout, kUSBPipeStalled:
            return true
        default:
            return false
        }
    }

    /// Computes how many seconds (0...`minimumWarmSeconds`) to wait before quitting DisplayLink Manager
    /// so it has enough time to complete its ~4s cold-dock unlock without delaying an already-warm dock.
    ///
    /// - Parameters:
    ///   - displayLinkLaunchedAt: `NSRunningApplication.launchDate` for DisplayLink Manager (nil if unknown).
    ///   - dockConnectedAt: Timestamp of the most recent live USB hotplug arrival, or `nil` if the dock was
    ///     already attached before `macLink.app` launched.
    ///   - now: Current timestamp.
    ///   - minimumWarmSeconds: Required dwell time once both DisplayLink and the dock are present (default 4.0s).
    public static func warmWaitRemaining(
        displayLinkLaunchedAt: Date?,
        dockConnectedAt: Date?,
        now: Date = Date(),
        minimumWarmSeconds: TimeInterval = defaultWarmDuration
    ) -> TimeInterval {
        guard minimumWarmSeconds > 0 else { return 0 }
        // DisplayLink cannot warm a dock until BOTH the process is running AND the dock is attached.
        let effectiveStart: Date?
        switch (displayLinkLaunchedAt, dockConnectedAt) {
        case let (launched?, connected?):
            effectiveStart = max(launched, connected)
        case let (launched?, nil):
            effectiveStart = launched
        case let (nil, connected?):
            effectiveStart = connected
        case (nil, nil):
            // Both were already present with unknown timestamps — wait the conservative window once.
            return minimumWarmSeconds
        }
        guard let start = effectiveStart else { return minimumWarmSeconds }
        let elapsed = max(0, now.timeIntervalSince(start))
        return max(0, minimumWarmSeconds - elapsed)
    }
}

/// One-shot loop-breaking state gate for automated DisplayLink handoff.
/// Prevents infinite launch/quit loops if DisplayLink Manager fails to unlock or refuses to quit.
public struct DisplayLinkHandoffGate: Equatable {
    public var autoHandoffEnabled: Bool
    public private(set) var coldHandoffAttempted: Bool = false
    public private(set) var busyHandoffAttempted: Bool = false
    public private(set) var hasStreamedSuccessfully: Bool = false

    public init(autoHandoffEnabled: Bool = true) {
        self.autoHandoffEnabled = autoHandoffEnabled
    }

    /// Consumes the single automatic cold-dock handoff attempt for the current dock attachment.
    public mutating func consumeColdHandoffAttempt() -> Bool {
        guard autoHandoffEnabled, !coldHandoffAttempted, !hasStreamedSuccessfully else {
            return false
        }
        coldHandoffAttempted = true
        return true
    }

    /// Consumes the single automatic DisplayLink-already-running handoff attempt.
    public mutating func consumeBusyHandoffAttempt() -> Bool {
        guard autoHandoffEnabled, !busyHandoffAttempted else {
            return false
        }
        busyHandoffAttempted = true
        return true
    }

    /// Records that at least one video frame streamed cleanly (proving the dock is warm).
    public mutating func markStreamingActive() {
        hasStreamedSuccessfully = true
        busyHandoffAttempted = false
    }

    /// Resets per-attachment state after USB detach/re-attach or system wake (dock may have lost power).
    public mutating func resetForReconnectOrWake() {
        coldHandoffAttempted = false
        busyHandoffAttempted = false
        hasStreamedSuccessfully = false
    }

    /// Resets loop breakers when the user explicitly requests Start / Retry / Manual Handoff.
    public mutating func resetForManualStart() {
        coldHandoffAttempted = false
        busyHandoffAttempted = false
        hasStreamedSuccessfully = false
    }
}

/// Hardware boot-epoch tracking using DL-6950 `RPC 0x73` (32-bit 1 MHz microsecond uptime counter).
/// Detects whether the dock remained powered since it was last unlocked, even across 71.58-minute 32-bit wraps.
public enum DisplayLinkBootEpochPolicy {
    /// Exact wrap period of a 32-bit 1 MHz counter: `2^32 / 1_000_000` seconds (~71.58 minutes).
    public static let uptimeCounterPeriodSeconds: TimeInterval = Double(UInt64(1) << 32) / 1_000_000.0
    public static let defaultBootToleranceSeconds: TimeInterval = 5.0
    public static let defaultFreshBootThresholdSeconds: TimeInterval = 15.0
    public static let defaultMaxBootEpochAgeSeconds: TimeInterval = 12 * 3600

    public static func estimatedBootEpoch(uptimeSeconds: TimeInterval, now: Date = Date()) -> TimeInterval {
        now.timeIntervalSince1970 - uptimeSeconds
    }

    /// Compares two estimated dock boot epochs modulo the 32-bit microsecond counter period.
    public static func isSameBootSession(
        bootEpochA: TimeInterval,
        bootEpochB: TimeInterval,
        toleranceSeconds: TimeInterval = defaultBootToleranceSeconds,
        maxAgeSeconds: TimeInterval? = defaultMaxBootEpochAgeSeconds
    ) -> Bool {
        if let maxAge = maxAgeSeconds, abs(bootEpochA - bootEpochB) > maxAge {
            return false
        }
        let period = uptimeCounterPeriodSeconds
        var delta = (bootEpochA - bootEpochB).truncatingRemainder(dividingBy: period)
        if delta > period / 2.0 {
            delta -= period
        } else if delta < -period / 2.0 {
            delta += period
        }
        return abs(delta) <= toleranceSeconds
    }

    /// Returns true when a newly hotplugged dock has a fresh boot uptime (< 15s) that does NOT
    /// match a previously warmed boot session (so DisplayLink Manager could not have warmed it yet).
    public static func isFreshColdBoot(
        uptimeSeconds: TimeInterval,
        bootEpoch: TimeInterval,
        savedWarmBootEpoch: TimeInterval?,
        recentlyHotplugged: Bool,
        freshBootThresholdSeconds: TimeInterval = defaultFreshBootThresholdSeconds
    ) -> Bool {
        guard recentlyHotplugged, uptimeSeconds >= 0, uptimeSeconds < freshBootThresholdSeconds else {
            return false
        }
        if let savedWarmBootEpoch, isSameBootSession(bootEpochA: bootEpoch, bootEpochB: savedWarmBootEpoch) {
            return false
        }
        return true
    }
}
