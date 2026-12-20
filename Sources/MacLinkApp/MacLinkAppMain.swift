import AppKit
import CoreFoundation
import CoreGraphics
import Foundation
import IOKit
import MacLinkCore
import ScreenCaptureKit

@MainActor
final class MacLinkAppController: NSObject, NSApplicationDelegate {
    private enum DriverState {
        case needsPermission
        case disconnected
        case stopped
        case starting
        case handoff(status: String)
        case stopping
        case running(displayID: CGDirectDisplayID, timing: DL3VideoModeTiming)
        case dockBusy(owner: String)
        case failed(String)
    }

    private enum HandoffMode {
        case alreadyRunning
        case coldBoot
    }

    private enum DockOwnerProbe: Equatable {
        case owned(String)
        case free
        case unavailable
    }

    private final class AsyncFileLogger: @unchecked Sendable {
        let url: URL
        private let maxBytes: UInt64
        private let queue = DispatchQueue(label: "maclink.log", qos: .utility)
        private let formatter = ISO8601DateFormatter()

        init(url: URL, maxBytes: UInt64 = 5 * 1024 * 1024) {
            self.url = url
            self.maxBytes = maxBytes
        }

        func reset() {
            let fileURL = url
            queue.async {
                try? FileManager.default.createDirectory(
                    at: fileURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try? Data().write(to: fileURL)
            }
        }

        func log(_ line: String) {
            let now = Date()
            queue.async {
                let ts = self.formatter.string(from: now)
                let msg = "[\(ts)] \(line)\n"
                guard let data = msg.data(using: .utf8) else { return }

                if let attrs = try? FileManager.default.attributesOfItem(atPath: self.url.path),
                   let size = attrs[.size] as? UInt64,
                   size + UInt64(data.count) > self.maxBytes {
                    let header = "[\(ts)] [log truncated at \(self.maxBytes) bytes]\n"
                    var resetData = header.data(using: .utf8) ?? Data()
                    resetData.append(data)
                    try? resetData.write(to: self.url, options: .atomic)
                    return
                }

                if let fh = try? FileHandle(forWritingTo: self.url) {
                    defer { try? fh.close() }
                    _ = try? fh.seekToEnd()
                    try? fh.write(contentsOf: data)
                } else {
                    try? data.write(to: self.url)
                }
            }
        }
    }

    private static let autoHandoffDefaultsKey = "macLink.autoHandoffDisplayLink"
    private static let warmBootEpochsDefaultsKey = "macLink.warmBootEpochs"
    private static let hiDPIDefaultsKey = "macLink.hiDPI"
    private static let targetRefreshHzDefaultsKey = "macLink.targetRefreshHz"
    private static let useType2CodecDefaultsKey = "macLink.useType2Codec"

    private struct DockNotifications {
        let port: IONotificationPortRef
        let source: CFRunLoopSource
        let arrivals: io_iterator_t
        let departures: io_iterator_t

        func remove() {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            IOObjectRelease(arrivals)
            IOObjectRelease(departures)
            IONotificationPortDestroy(port)
        }
    }

    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private let statusMenuItem = NSMenuItem(title: "macLink: Initializing...", action: nil, keyEquivalent: "")
    private let metricsMenuItem = NSMenuItem(title: "No active stream", action: nil, keyEquivalent: "")
    private let telemetryMenuItem = NSMenuItem()
    private let telemetryView = MenuTelemetryView()
    private var telemetryHistory = TelemetryHistory(capacity: 30)
    private let startStopMenuItem = NSMenuItem(title: "Start Driver", action: #selector(toggleDriver), keyEquivalent: "s")
    private let takeoverMenuItem = NSMenuItem(
        title: "Quit DisplayLink Manager & Start",
        action: #selector(quitDisplayLinkAndStart),
        keyEquivalent: ""
    )
    private let permissionMenuItem = NSMenuItem(
        title: "Open Screen Recording Settings...",
        action: #selector(openScreenRecordingSettings),
        keyEquivalent: ""
    )
    private let refreshRateMenuItem = NSMenuItem(
        title: "Refresh Rate",
        action: nil,
        keyEquivalent: ""
    )
    private let refreshRateSubmenu = NSMenu()
    private let hiDPIMenuItem = NSMenuItem(
        title: "HiDPI (Retina Scaling)",
        action: #selector(toggleHiDPI),
        keyEquivalent: ""
    )
    private let codecMenuItem = NSMenuItem(
        title: "Codec",
        action: nil,
        keyEquivalent: ""
    )
    private let codecSubmenu = NSMenu()
    private let type2CodecItem = NSMenuItem(
        title: "Metal Wavelet (Recommended)",
        action: #selector(selectCodec(_:)),
        keyEquivalent: ""
    )
    private let rawCodecItem = NSMenuItem(
        title: "Uncompressed Raw (Lossless)",
        action: #selector(selectCodec(_:)),
        keyEquivalent: ""
    )
    private let autoHandoffMenuItem = NSMenuItem(
        title: "Auto-Handoff Cold Dock (DisplayLink)",
        action: #selector(toggleAutoHandoff),
        keyEquivalent: ""
    )
    private let openLogMenuItem = NSMenuItem(
        title: "Open Log File...",
        action: #selector(openLogFile),
        keyEquivalent: ""
    )
    private let quitMenuItem = NSMenuItem(title: "Quit macLink", action: #selector(quitApp), keyEquivalent: "q")

    private var driver: MacLinkNativeDriver?
    private var inFlightStartDriver: MacLinkNativeDriver?
    private var state: DriverState = .stopped
    private var availableRefreshRatesHz: [UInt16] = []
    private var options: MacLinkNativeDriver.Options = {
        var opts = MacLinkNativeDriver.Options()
        let defaults = UserDefaults.standard
        opts.hiDPI = defaults.object(forKey: MacLinkAppController.hiDPIDefaultsKey) as? Bool
        let savedHz = defaults.integer(forKey: MacLinkAppController.targetRefreshHzDefaultsKey)
        if savedHz > 0 && savedHz <= Int(UInt16.max) {
            opts.targetRefreshHz = UInt16(savedHz)
        }
        if let savedType2 = defaults.object(forKey: MacLinkAppController.useType2CodecDefaultsKey) as? Bool {
            opts.useType2Codec = savedType2
        }
        return opts
    }()
    private var handoffGate: DisplayLinkHandoffGate = {
        let defaults = UserDefaults.standard
        let enabled = defaults.object(forKey: MacLinkAppController.autoHandoffDefaultsKey) as? Bool ?? true
        return DisplayLinkHandoffGate(autoHandoffEnabled: enabled)
    }()
    private var dockNotifications: DockNotifications?
    private var dockServices: Set<UInt64> = []
    private var dockConnectedAt: Date?
    private var pendingColdHandoffUntilNs: UInt64?
    private var activeDockSerial: String?
    private var powerObservers: [NSObjectProtocol] = []
    private var wakeTask: Task<Void, Never>?
    private var handoffTask: Task<Void, Never>?
    private var activeHandoffToken: UUID?
    private var attachTask: Task<Void, Never>?
    private var lifecycleTask: Task<Void, Never>?
    private var isSleeping = false
    private var isTerminating = false
    private var userStopped = false
    private var startRequested = false
    private var stopRequested = false
    private var stopFailure: String?
    private var stopNeedsPermission = false
    private var lastDriverStartedAtNs: UInt64?
    private var rapidDisconnectCount = 0
    private var autoStartBlocked = false
    private var metricsTimer: Timer?
    private var lastBytesSent = 0
    private var lastFramesSent = 0
    private var lastMetricsSampleNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    private var lastLoggedTransferError: String?
    private var loggedFirstFrame = false
    private let fileLogger: AsyncFileLogger = {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs", isDirectory: true)
        return AsyncFileLogger(url: dir.appendingPathComponent("macLink.log"))
    }()

    private var logURL: URL { fileLogger.url }

    deinit {
        dockNotifications?.remove()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        resetLog()
        log("macLink.app launched (pid=\(ProcessInfo.processInfo.processIdentifier))")
        setupMenuBar()
        observePower()
        startDriver(requestPermission: true)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTerminating else { return .terminateLater }
        isTerminating = true
        log("macLink.app terminating; stopping driver")

        wakeTask?.cancel()
        cancelHandoff()
        pendingColdHandoffUntilNs = nil
        attachTask?.cancel()
        attachTask = nil
        let center = NSWorkspace.shared.notificationCenter
        for observer in powerObservers { center.removeObserver(observer) }
        powerObservers.removeAll()
        dockNotifications?.remove()
        dockNotifications = nil

        stopDriver()
        let shutdown = lifecycleTask
        Task {
            await shutdown?.value
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private func observePower() {
        let center = NSWorkspace.shared.notificationCenter
        powerObservers = [
            center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                MainActor.assumeIsolated { self.willSleep() }
            },
            center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                MainActor.assumeIsolated { self.didWake() }
            }
        ]
    }

    private func willSleep() {
        isSleeping = true
        wakeTask?.cancel()
        wakeTask = nil
        cancelHandoff()
        pendingColdHandoffUntilNs = nil
        attachTask?.cancel()
        attachTask = nil
        if driver != nil || lifecycleTask != nil {
            stopDriver()
        } else {
            showIdleState()
        }
    }

    private func didWake() {
        attachTask?.cancel()
        attachTask = nil
        wakeTask?.cancel()
        wakeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled, let self else { return }
            self.wakeTask = nil
            self.isSleeping = false
            self.handoffGate.resetForReconnectOrWake()
            if self.autoStartBlocked {
                if case .failed = self.state {
                    self.refreshUI()
                } else if !self.dockServices.isEmpty {
                    self.state = .failed(
                        "Dock rebooted repeatedly — auto-reconnect paused. Click Start Driver manually."
                    )
                    self.refreshUI()
                } else {
                    self.showIdleState()
                }
                return
            }
            // If a USB hotplug arrived during the wake window, let its 2s settle timer start the driver.
            if self.attachTask == nil {
                self.startDriver()
            }
        }
    }

    private func observeDock() throws {
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else {
            throw MacLinkUSBError.iokitFailure(operation: "IONotificationPortCreate", code: kIOReturnError)
        }
        var arrivals: io_iterator_t = 0
        var departures: io_iterator_t = 0
        defer {
            if dockNotifications == nil {
                if arrivals != 0 { IOObjectRelease(arrivals) }
                if departures != 0 { IOObjectRelease(departures) }
                IONotificationPortDestroy(port)
            }
        }
        guard let source = IONotificationPortGetRunLoopSource(port)?.takeUnretainedValue() else {
            throw MacLinkUSBError.iokitFailure(operation: "IONotificationPortGetRunLoopSource", code: kIOReturnError)
        }

        let callback: IOServiceMatchingCallback = { context, iterator in
            guard let context else { return }
            let controller = Unmanaged<MacLinkAppController>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { controller.dockServicesChanged(iterator) }
        }
        let context = Unmanaged.passUnretained(self).toOpaque()
        func register(_ notification: String) throws -> io_iterator_t {
            guard let matching: NSMutableDictionary = IOServiceMatching("IOUSBHostDevice") else {
                throw MacLinkUSBError.iokitFailure(operation: "IOServiceMatching", code: kIOReturnError)
            }
            matching[kIOPropertyMatchKey] = ["idVendor": NSNumber(value: 0x17e9), "idProduct": NSNumber(value: options.productID)]
            var iterator: io_iterator_t = 0
            let result = IOServiceAddMatchingNotification(port, notification, matching, callback, context, &iterator)
            guard result == KERN_SUCCESS else {
                throw MacLinkUSBError.iokitFailure(operation: "IOServiceAddMatchingNotification(\(notification))", code: result)
            }
            return iterator
        }

        departures = try register(kIOTerminatedNotification)
        drainDockServices(departures, attached: false)
        arrivals = try register(kIOFirstMatchNotification)
        drainDockServices(arrivals, attached: true)
        dockNotifications = DockNotifications(port: port, source: source, arrivals: arrivals, departures: departures)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }

    @discardableResult
    private func drainDockServices(_ iterator: io_iterator_t, attached: Bool) -> Bool {
        var changed = false
        while true {
            let service = IOIteratorNext(iterator)
            guard service != 0 else { return changed }
            defer { IOObjectRelease(service) }
            var entryID: UInt64 = 0
            let result = IORegistryEntryGetRegistryEntryID(service, &entryID)
            guard result == KERN_SUCCESS else {
                log("USB dock registry ID lookup failed (\(result))")
                continue
            }
            if attached {
                if dockServices.insert(entryID).inserted { changed = true }
            } else if dockServices.remove(entryID) != nil {
                changed = true
            }
        }
    }

    private func dockServicesChanged(_ iterator: io_iterator_t) {
        guard let dockNotifications else { return }
        let wasConnected = !dockServices.isEmpty
        let attached = iterator == dockNotifications.arrivals
        guard drainDockServices(iterator, attached: attached) else { return }
        if attached {
            guard !wasConnected else { return }
            log("Dock connected")
            dockConnectedAt = Date()
            if let pendingUntilNs = pendingColdHandoffUntilNs,
               DispatchTime.now().uptimeNanoseconds < pendingUntilNs {
                pendingColdHandoffUntilNs = nil
                log("Cold dock reconnected after pre-flight check; scheduling DisplayLink 4s handoff")
                attachTask?.cancel()
                attachTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    guard !Task.isCancelled, let self else { return }
                    self.attachTask = nil
                    self.beginDisplayLinkHandoff(mode: .coldBoot, settleBeforeLaunchMs: 0)
                }
                return
            }
            pendingColdHandoffUntilNs = nil
            handoffGate.resetForReconnectOrWake()
            if autoStartBlocked {
                let message = "Dock rebooted repeatedly — auto-reconnect paused. Click Start Driver manually."
                log(message)
                state = .failed(message)
                refreshUI()
                return
            }
            // Wait 2s after USB hotplug so dock firmware and macOS USB enumeration settle
            // before opening Interface 0 or creating a CGVirtualDisplay.
            attachTask?.cancel()
            attachTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard !Task.isCancelled, let self else { return }
                self.attachTask = nil
                self.startDriver()
            }
        } else {
            log("Dock disconnected")
            let nowNs = DispatchTime.now().uptimeNanoseconds
            let expectingColdReboot = pendingColdHandoffUntilNs.map { nowNs < $0 } ?? false
            let startedWithZeroFrames: Bool
            if let activeDriver = driver,
               let startedAtNs = lastDriverStartedAtNs,
               nowNs >= startedAtNs,
               nowNs - startedAtNs < 5_000_000_000,
               activeDriver.metrics.framesSent == 0 {
                startedWithZeroFrames = true
            } else {
                startedWithZeroFrames = false
            }

            if dockServices.isEmpty {
                dockConnectedAt = nil
                availableRefreshRatesHz = []
                cancelHandoff()
            }
            attachTask?.cancel()
            attachTask = nil

            if expectingColdReboot {
                log("Dock detached during cold-dock pre-flight; awaiting reconnect for DisplayLink handoff")
                lastDriverStartedAtNs = nil
                stopDriver(restart: false)
                return
            }
            if startedWithZeroFrames && handoffGate.consumeColdHandoffAttempt() {
                log("Dock disconnected within <5s with 0 frames sent — scheduling DisplayLink cold-dock handoff on reconnect")
                pendingColdHandoffUntilNs = nowNs + 10_000_000_000
                lastDriverStartedAtNs = nil
                stopDriver(restart: false)
                return
            }

            handoffGate.resetForReconnectOrWake()
            let wasRapidFault: Bool
            if case .starting = state {
                wasRapidFault = true
            } else if let startedAtNs = lastDriverStartedAtNs,
                      nowNs >= startedAtNs,
                      nowNs - startedAtNs < 10_000_000_000 {
                wasRapidFault = true
            } else {
                wasRapidFault = false
            }
            lastDriverStartedAtNs = nil
            if wasRapidFault {
                rapidDisconnectCount += 1
                if rapidDisconnectCount >= 2 {
                    autoStartBlocked = true
                    log("Crash-loop breaker tripped after \(rapidDisconnectCount) rapid disconnects; pausing auto-reconnect")
                }
            }
            // If multiple docks match, we may have lost the one the driver opened.
            stopDriver(restart: !dockServices.isEmpty && !autoStartBlocked)
        }
    }

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.menu = menu
        menu.autoenablesItems = false

        statusMenuItem.isEnabled = false
        metricsMenuItem.isEnabled = false
        telemetryMenuItem.view = telemetryView
        telemetryMenuItem.isHidden = true

        startStopMenuItem.target = self
        takeoverMenuItem.target = self
        permissionMenuItem.target = self
        hiDPIMenuItem.target = self
        autoHandoffMenuItem.target = self
        openLogMenuItem.target = self
        quitMenuItem.target = self
        codecSubmenu.autoenablesItems = false
        type2CodecItem.target = self
        type2CodecItem.tag = 1
        type2CodecItem.toolTip = "GPU Haar wavelet + Huffman compression (Type-2 0x40). Up to 100 Hz with low USB bandwidth."
        rawCodecItem.target = self
        rawCodecItem.tag = 0
        rawCodecItem.toolTip = "Raw uncompressed 32-bit BGRA pixels (RawRect 0x03). Pixel-perfect lossless, 60 Hz cap, high USB bandwidth."
        if #available(macOS 14.4, *) {
            type2CodecItem.subtitle = "GPU-compressed Type-2 (0x40) · up to 100 Hz · low bandwidth"
            rawCodecItem.subtitle = "Raw BGRA pixels (0x03) · 60 Hz cap · high bandwidth"
        }
        codecSubmenu.addItem(type2CodecItem)
        codecSubmenu.addItem(rawCodecItem)
        codecMenuItem.submenu = codecSubmenu
        refreshRateSubmenu.autoenablesItems = false
        refreshRateMenuItem.submenu = refreshRateSubmenu

        menu.addItem(statusMenuItem)
        menu.addItem(metricsMenuItem)
        menu.addItem(telemetryMenuItem)
        menu.addItem(.separator())
        menu.addItem(startStopMenuItem)
        menu.addItem(takeoverMenuItem)
        menu.addItem(permissionMenuItem)
        menu.addItem(.separator())
        menu.addItem(codecMenuItem)
        menu.addItem(refreshRateMenuItem)
        menu.addItem(hiDPIMenuItem)
        menu.addItem(autoHandoffMenuItem)
        menu.addItem(.separator())
        menu.addItem(openLogMenuItem)
        menu.addItem(.separator())
        menu.addItem(quitMenuItem)

        refreshUI()
    }

    private func refreshUI() {
        let symbolName: String
        var canChangeOptions = !isTerminating
        var showTelemetryGraphs = false
        switch state {
        case .needsPermission:
            symbolName = "display.trianglebadge.exclamationmark"
            statusMenuItem.title = "Permission Required: Screen Recording"
            metricsMenuItem.title = "Enable macLink in Settings, then relaunch"
            startStopMenuItem.title = "Start Driver"
            startStopMenuItem.isEnabled = true
            takeoverMenuItem.isHidden = true
            permissionMenuItem.isHidden = false
        case .disconnected:
            symbolName = "display"
            statusMenuItem.title = "Dock disconnected (waiting for plug-in)"
            metricsMenuItem.title = "No active stream"
            startStopMenuItem.title = "Start Driver"
            startStopMenuItem.isEnabled = false
            takeoverMenuItem.isHidden = true
            permissionMenuItem.isHidden = CGPreflightScreenCaptureAccess()
        case .stopped:
            symbolName = "display"
            statusMenuItem.title = "macLink: Stopped"
            metricsMenuItem.title = "No active stream"
            startStopMenuItem.title = "Start Driver"
            startStopMenuItem.isEnabled = true
            takeoverMenuItem.isHidden = true
            permissionMenuItem.isHidden = CGPreflightScreenCaptureAccess()
        case .starting:
            symbolName = "display"
            statusMenuItem.title = "macLink: Connecting to DL-6950..."
            metricsMenuItem.title = "Initializing display..."
            startStopMenuItem.title = "Starting..."
            startStopMenuItem.isEnabled = false
            takeoverMenuItem.isHidden = true
            permissionMenuItem.isHidden = true
            canChangeOptions = false
        case let .handoff(status):
            symbolName = "arrow.triangle.2.circlepath"
            statusMenuItem.title = status
            metricsMenuItem.title = "DisplayLink Manager handoff in progress"
            startStopMenuItem.title = "Cancel Handoff"
            startStopMenuItem.isEnabled = true
            takeoverMenuItem.isHidden = true
            permissionMenuItem.isHidden = true
            canChangeOptions = false
        case .stopping:
            symbolName = "display"
            statusMenuItem.title = "macLink: Stopping..."
            metricsMenuItem.title = "Closing USB connection..."
            startStopMenuItem.title = "Stopping..."
            startStopMenuItem.isEnabled = false
            takeoverMenuItem.isHidden = true
            permissionMenuItem.isHidden = true
            canChangeOptions = false
        case let .running(displayID, timing):
            symbolName = "display.2"
            statusMenuItem.title = "Active: \(timing.hActive)×\(timing.vActive) @ \(timing.refreshRateHz)Hz (id=\(displayID))"
            startStopMenuItem.title = "Stop Driver"
            startStopMenuItem.isEnabled = true
            takeoverMenuItem.isHidden = true
            permissionMenuItem.isHidden = true
            showTelemetryGraphs = true
        case let .dockBusy(owner):
            symbolName = "display.trianglebadge.exclamationmark"
            statusMenuItem.title = "Dock busy: \(owner)"
            metricsMenuItem.title = "Quit DisplayLink Manager to hand over USB"
            startStopMenuItem.title = "Retry Start"
            startStopMenuItem.isEnabled = true
            takeoverMenuItem.title = "Quit DisplayLink Manager & Start"
            takeoverMenuItem.isHidden = false
            permissionMenuItem.isHidden = true
        case let .failed(message):
            symbolName = "display.trianglebadge.exclamationmark"
            statusMenuItem.title = "Error: \(message)"
            metricsMenuItem.title = "See macLink.log for details"
            startStopMenuItem.title = "Retry Start"
            startStopMenuItem.isEnabled = true
            takeoverMenuItem.title = runningDisplayLinkApps().isEmpty
                ? "Warm Dock via DisplayLink & Start"
                : "Quit DisplayLink Manager & Start"
            takeoverMenuItem.isHidden = displayLinkAppURL() == nil && runningDisplayLinkApps().isEmpty
            permissionMenuItem.isHidden = CGPreflightScreenCaptureAccess()
        }

        if isSleeping || isTerminating {
            startStopMenuItem.isEnabled = false
        }
        metricsMenuItem.isHidden = showTelemetryGraphs
        telemetryMenuItem.isHidden = !showTelemetryGraphs
        takeoverMenuItem.isEnabled = !isSleeping && !isTerminating && !dockServices.isEmpty
        codecMenuItem.isEnabled = canChangeOptions
        type2CodecItem.isEnabled = canChangeOptions
        rawCodecItem.isEnabled = canChangeOptions
        codecMenuItem.title = options.useType2Codec ? "Codec (Metal Wavelet)" : "Codec (Uncompressed Raw)"
        type2CodecItem.state = options.useType2Codec ? .on : .off
        rawCodecItem.state = options.useType2Codec ? .off : .on
        hiDPIMenuItem.isEnabled = canChangeOptions
        refreshRateMenuItem.isEnabled = canChangeOptions
        autoHandoffMenuItem.isEnabled = !isTerminating
        hiDPIMenuItem.state = effectiveHiDPIEnabled ? .on : .off
        autoHandoffMenuItem.state = handoffGate.autoHandoffEnabled ? .on : .off
        rebuildRefreshRateSubmenu(enabled: canChangeOptions)
        if let button = statusItem.button {
            let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "macLink")
            img?.isTemplate = true
            button.image = img
            button.toolTip = statusMenuItem.title
        }
    }

    @objc private func toggleDriver() {
        switch state {
        case .running:
            userStopped = true
            stopDriver()
        case .handoff:
            log("User canceled DisplayLink handoff")
            userStopped = true
            pendingColdHandoffUntilNs = nil
            cancelHandoff()
            showIdleState()
        case .disconnected, .starting, .stopping:
            return
        case .needsPermission, .stopped, .dockBusy, .failed:
            userStopped = false
            rapidDisconnectCount = 0
            autoStartBlocked = false
            lastDriverStartedAtNs = nil
            pendingColdHandoffUntilNs = nil
            handoffGate.resetForManualStart()
            attachTask?.cancel()
            attachTask = nil
            startDriver(requestPermission: true)
        }
    }

    @objc private func quitDisplayLinkAndStart() {
        userStopped = false
        rapidDisconnectCount = 0
        autoStartBlocked = false
        lastDriverStartedAtNs = nil
        pendingColdHandoffUntilNs = nil
        handoffGate.resetForManualStart()
        attachTask?.cancel()
        attachTask = nil
        let mode: HandoffMode = runningDisplayLinkApps().isEmpty ? .coldBoot : .alreadyRunning
        beginDisplayLinkHandoff(mode: mode, requestPermission: true, settleBeforeLaunchMs: 0)
    }

    @objc private func toggleAutoHandoff() {
        handoffGate.autoHandoffEnabled.toggle()
        UserDefaults.standard.set(handoffGate.autoHandoffEnabled, forKey: Self.autoHandoffDefaultsKey)
        log("Auto-Handoff DisplayLink set to \(handoffGate.autoHandoffEnabled ? "ON" : "OFF")")
        refreshUI()
    }

    @objc private func openScreenRecordingSettings() {
        _ = CGRequestScreenCaptureAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    private var effectiveHiDPIEnabled: Bool {
        if let explicit = options.hiDPI {
            return explicit
        }
        if case let .running(_, timing) = state {
            return VirtualDisplayConfig.defaultHiDPI(width: Int(timing.hActive), height: Int(timing.vActive))
        }
        return true
    }

    @objc private func toggleHiDPI() {
        let next = !effectiveHiDPIEnabled
        options.hiDPI = next
        UserDefaults.standard.set(next, forKey: Self.hiDPIDefaultsKey)
        log("HiDPI (Retina Scaling) set to \(next ? "ON" : "OFF")")
        applyOptions()
    }

    private func rebuildRefreshRateSubmenu(enabled: Bool) {
        let runningHz: UInt16?
        if case let .running(_, timing) = state {
            runningHz = timing.refreshRateHz
        } else {
            runningHz = nil
        }

        let maxCodecHz: UInt16 = options.useType2Codec ? 100 : 60
        let filteredRates = availableRefreshRatesHz.filter { $0 <= maxCodecHz }

        if let explicitHz = options.targetRefreshHz {
            if let runningHz, runningHz != explicitHz {
                refreshRateMenuItem.title = "Refresh Rate (\(runningHz) Hz · capped)"
            } else {
                refreshRateMenuItem.title = "Refresh Rate (\(explicitHz) Hz)"
            }
        } else if let runningHz {
            refreshRateMenuItem.title = "Refresh Rate (Auto · \(runningHz) Hz)"
        } else {
            refreshRateMenuItem.title = "Refresh Rate (Auto)"
        }

        refreshRateSubmenu.removeAllItems()
        let autoTitle: String
        if let topHz = filteredRates.first ?? runningHz {
            autoTitle = "Auto (\(topHz) Hz)"
        } else {
            autoTitle = "Auto (Monitor Preferred)"
        }
        let autoItem = NSMenuItem(title: autoTitle, action: #selector(selectRefreshRate(_:)), keyEquivalent: "")
        autoItem.target = self
        autoItem.tag = 0
        autoItem.state = options.targetRefreshHz == nil ? .on : .off
        autoItem.isEnabled = enabled
        refreshRateSubmenu.addItem(autoItem)
        refreshRateSubmenu.addItem(.separator())

        var rates = Set(filteredRates)
        if let runningHz { rates.insert(runningHz) }
        if let explicitHz = options.targetRefreshHz, explicitHz <= maxCodecHz {
            rates.insert(explicitHz)
        }
        rates.insert(60)
        for hz in rates.sorted(by: >) {
            let item = NSMenuItem(title: "\(hz) Hz", action: #selector(selectRefreshRate(_:)), keyEquivalent: "")
            item.target = self
            item.tag = Int(hz)
            item.state = options.targetRefreshHz == hz ? .on : .off
            item.isEnabled = enabled
            refreshRateSubmenu.addItem(item)
        }
    }

    @objc private func selectRefreshRate(_ sender: NSMenuItem) {
        let selected: UInt16? = sender.tag > 0 ? UInt16(sender.tag) : nil
        guard selected != options.targetRefreshHz else { return }
        options.targetRefreshHz = selected
        options.force60Hz = false
        UserDefaults.standard.set(Int(selected ?? 0), forKey: Self.targetRefreshHzDefaultsKey)
        log("Refresh rate set to \(selected.map { "\($0) Hz" } ?? "Auto")")
        applyOptions()
    }

    @objc private func selectCodec(_ sender: NSMenuItem) {
        let useType2 = sender.tag != 0
        guard useType2 != options.useType2Codec else { return }
        options.useType2Codec = useType2
        UserDefaults.standard.set(useType2, forKey: Self.useType2CodecDefaultsKey)
        log("Codec set to \(useType2 ? "Metal Wavelet (Type-2 0x40)" : "Uncompressed Raw (RawRect 0x03)")")
        applyOptions()
    }

    private func applyOptions() {
        if case .running = state {
            stopDriver(restart: true)
        } else {
            refreshUI()
        }
    }

    @objc private func openLogFile() {
        NSWorkspace.shared.open(logURL)
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    private var canStartDriver: Bool {
        !isTerminating && !isSleeping && !userStopped && !autoStartBlocked && handoffTask == nil && !dockServices.isEmpty
    }

    private func startDriver(requestPermission: Bool = false) {
        guard !isTerminating else { return }
        if dockNotifications == nil {
            do {
                try observeDock()
            } catch {
                log("Error observing USB dock: \(error.localizedDescription)")
                state = .failed(error.localizedDescription)
                refreshUI()
                return
            }
        }
        if requestPermission && !CGPreflightScreenCaptureAccess() {
            log("Screen Recording TCC not granted; requesting access")
            _ = CGRequestScreenCaptureAccess()
        }
        guard canStartDriver, CGPreflightScreenCaptureAccess() else {
            if lifecycleTask == nil, driver == nil { showIdleState() }
            return
        }
        if case .starting = state {
            return
        }
        startRequested = true
        runLifecycle()
    }

    private func stopDriver(restart: Bool = false, failure: String? = nil, needsPermission: Bool = false) {
        stopRequested = true
        stopFailure = failure
        stopNeedsPermission = needsPermission
        startRequested = restart
        inFlightStartDriver?.cancelStart()
        metricsTimer?.invalidate()
        metricsTimer = nil
        if !isTerminating, dockNotifications != nil {
            if dockServices.isEmpty {
                state = .disconnected
            } else if handoffTask == nil {
                state = .stopping
            }
            refreshUI()
        }
        runLifecycle()
    }

    // USB ownership stays exclusive even if a detach, sleep or restart arrives during a cold boot.
    private func runLifecycle() {
        guard lifecycleTask == nil else { return }
        lifecycleTask = Task {
            while stopRequested || startRequested {
                if stopRequested {
                    stopRequested = false
                    await stopDriverAsync()
                    guard !stopRequested else { continue }
                    let failure = stopFailure
                    let needsPermission = stopNeedsPermission
                    stopFailure = nil
                    stopNeedsPermission = false
                    guard !startRequested else { continue }
                    if needsPermission, !isTerminating, !dockServices.isEmpty {
                        state = .needsPermission
                        refreshUI()
                    } else if let failure, !isTerminating, !dockServices.isEmpty {
                        state = .failed(failure)
                        refreshUI()
                    } else {
                        showIdleState()
                    }
                } else {
                    startRequested = false
                    if driver == nil {
                        if canStartDriver, CGPreflightScreenCaptureAccess() {
                            await startDriverAsync()
                        } else {
                            showIdleState()
                        }
                    }
                }
            }
            lifecycleTask = nil
        }
    }

    private func showIdleState() {
        guard !isTerminating, dockNotifications != nil else { return }
        if dockServices.isEmpty {
            state = .disconnected
        } else if handoffTask != nil {
            if case .handoff = state {
                refreshUI()
                return
            }
            state = .handoff(status: "Handing off DisplayLink...")
        } else {
            state = CGPreflightScreenCaptureAccess() ? .stopped : .needsPermission
        }
        refreshUI()
    }

    private func startDriverAsync() async {
        state = .starting
        refreshUI()

        do {
            var startOptions = options
            let serial = await currentDockSerial()
            startOptions.preflightWarmCheck = true
            startOptions.knownWarmBootEpoch = savedWarmBootEpoch(forSerial: serial)
            startOptions.recentlyHotplugged = (dockConnectedAt.map { Date().timeIntervalSince($0) < 12.0 } ?? false)
                && runningDisplayLinkApps().isEmpty

            let newDriver = try MacLinkNativeDriver(options: startOptions)
            newDriver.onLog = { [weak self] msg in
                Task { @MainActor in self?.log(msg) }
            }
            newDriver.onCaptureError = { [weak self, weak newDriver] error in
                Task { @MainActor in
                    guard let newDriver else { return }
                    self?.handleCaptureError(error, from: newDriver)
                }
            }
            newDriver.onTransferError = { [weak self, weak newDriver] error in
                Task { @MainActor in
                    guard let newDriver else { return }
                    self?.handleTransferError(error, from: newDriver)
                }
            }
            let displayID: CGDirectDisplayID
            let timing: DL3VideoModeTiming
            inFlightStartDriver = newDriver
            defer {
                if inFlightStartDriver === newDriver {
                    inFlightStartDriver = nil
                }
            }
            do {
                (displayID, timing) = try await newDriver.start()
            } catch {
                await newDriver.stop()
                throw error
            }
            guard canStartDriver, !stopRequested else {
                await newDriver.stop()
                return
            }

            driver = newDriver
            availableRefreshRatesHz = newDriver.availableRefreshRatesHz
            activeDockSerial = newDriver.detectedSerialNumber ?? serial
            lastDriverStartedAtNs = DispatchTime.now().uptimeNanoseconds
            lastBytesSent = 0
            lastFramesSent = 0
            lastMetricsSampleNs = DispatchTime.now().uptimeNanoseconds
            lastLoggedTransferError = nil
            loggedFirstFrame = false
            telemetryHistory.reset()
            telemetryView.update(history: telemetryHistory, targetFPS: Double(timing.refreshRateHz))
            state = .running(displayID: displayID, timing: timing)
            if let error = newDriver.lastCaptureError {
                handleCaptureError(error, from: newDriver)
                if !stopRequested, handoffTask == nil {
                    startMetricsTimer()
                    refreshUI()
                }
                return
            }
            if let error = newDriver.lastTransferError {
                handleTransferError(error, from: newDriver)
                if !stopRequested, handoffTask == nil {
                    startMetricsTimer()
                    refreshUI()
                }
                return
            }
            let outId = newDriver.activeOutputId ?? startOptions.outputId
            log("Driver started: displayID=\(displayID) output=\(outId) mode=\(timing.hActive)x\(timing.vActive)@\(timing.refreshRateHz)Hz hiDPI=\(effectiveHiDPIEnabled)")
            startMetricsTimer()
            refreshUI()
        } catch {
            if error is CancellationError, (isTerminating || isSleeping || userStopped || stopRequested) {
                log("Driver start canceled cleanly")
                return
            }
            log("Error starting driver: \(error.localizedDescription)")
            guard !isTerminating, !isSleeping, !userStopped else { return }

            let isPreflightCold: Bool
            if case MacLinkDriverError.coldDockDetected = error {
                isPreflightCold = true
            } else {
                isPreflightCold = DisplayLinkHandoffPolicy.isColdDockTransferError(error, framesSent: 0)
            }
            if isPreflightCold {
                if handoffGate.consumeColdHandoffAttempt() {
                    if rapidDisconnectCount > 0 {
                        rapidDisconnectCount = max(0, rapidDisconnectCount - 1)
                        autoStartBlocked = false
                    }
                    pendingColdHandoffUntilNs = DispatchTime.now().uptimeNanoseconds + 10_000_000_000
                    if !dockServices.isEmpty {
                        log("Cold DL-6950 detected before display creation; initiating zero-flash 4s DisplayLink handoff")
                        beginDisplayLinkHandoff(mode: .coldBoot, settleBeforeLaunchMs: 400)
                    } else {
                        log("Cold DL-6950 detached during pre-flight; will launch DisplayLink Manager as soon as it reconnects")
                    }
                    return
                }
                guard !dockServices.isEmpty else { return }
                let message = handoffGate.autoHandoffEnabled
                    ? "Cold dock handoff did not unlock video; try Warm Dock or launch DisplayLink Manager once"
                    : "Cold dock detected before display creation; enable Auto-Handoff or click Warm Dock"
                state = .failed(message)
                refreshUI()
                return
            }

            guard canStartDriver, !stopRequested else { return }
            if let usbError = error as? MacLinkUSBError, case let .exclusiveAccessHeld(owner) = usbError {
                let isDisplayLink = DisplayLinkHandoffPolicy.isDisplayLinkOwner(owner) || !runningDisplayLinkApps().isEmpty
                if isDisplayLink && handoffGate.consumeBusyHandoffAttempt() {
                    log("DisplayLink Manager holds USB Interface 0; initiating smart handoff")
                    beginDisplayLinkHandoff(mode: .alreadyRunning)
                    return
                }
                state = .dockBusy(owner: owner ?? "another process")
            } else if Self.isScreenRecordingPermissionError(error) {
                state = .needsPermission
            } else {
                state = .failed(error.localizedDescription)
            }
            refreshUI()
        }
    }

    private func stopDriverAsync() async {
        guard let active = driver else { return }
        driver = nil
        activeDockSerial = nil
        await active.stop()
        log("Driver stopped cleanly")
    }

    private func startMetricsTimer() {
        metricsTimer?.invalidate()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.updateMetrics()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        metricsTimer = timer
    }

    private static func isScreenRecordingPermissionError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == SCStreamErrorDomain,
           nsError.code == SCStreamError.userDeclined.rawValue {
            return true
        }
        return error.localizedDescription.localizedCaseInsensitiveContains("TCC")
    }

    private func handleCaptureError(_ error: Error, from failedDriver: MacLinkNativeDriver) {
        guard driver === failedDriver, case .running = state else { return }
        let message = "Screen capture stopped: \(error.localizedDescription)"
        log(message)
        if Self.isScreenRecordingPermissionError(error) {
            stopDriver(needsPermission: true)
        } else {
            stopDriver(failure: message)
        }
    }

    private func handleTransferError(_ error: Error, from failedDriver: MacLinkNativeDriver) {
        guard driver === failedDriver, case .running = state, handoffTask == nil else { return }
        let desc = error.localizedDescription
        if desc != lastLoggedTransferError {
            lastLoggedTransferError = desc
            log("Transfer error: \(desc)")
        }
        let framesSent = failedDriver.metrics.framesSent
        if DisplayLinkHandoffPolicy.isColdDockTransferError(error, framesSent: framesSent) {
            if handoffGate.consumeColdHandoffAttempt() {
                log("Cold DL-6950 detected on Frame 1 (\(desc)); starting automated 4s DisplayLink handoff")
                beginDisplayLinkHandoff(mode: .coldBoot)
                return
            }
            let message = handoffGate.autoHandoffEnabled
                ? "Cold dock handoff did not unlock video; try Warm Dock or launch DisplayLink Manager once"
                : "Cold dock detected (EP 0x08 stalled on Frame 1); enable Auto-Handoff or run DisplayLink Manager once"
            log(message)
            stopDriver(failure: message)
            return
        }

        // DL3AsyncTransferQueue permanently stops on any transfer error; recover cleanly instead of freezing.
        guard !isTerminating, !isSleeping, !userStopped, !dockServices.isEmpty else {
            stopDriver(restart: false)
            return
        }

        let nowNs = DispatchTime.now().uptimeNanoseconds
        let isRapidFault: Bool
        if let startedAtNs = lastDriverStartedAtNs, nowNs >= startedAtNs {
            isRapidFault = (nowNs - startedAtNs) < 10_000_000_000
        } else {
            isRapidFault = true
        }
        lastDriverStartedAtNs = nil
        if isRapidFault {
            rapidDisconnectCount += 1
            if rapidDisconnectCount >= 2 {
                autoStartBlocked = true
                log("Crash-loop breaker tripped after \(rapidDisconnectCount) rapid transfer failures; pausing auto-restart")
            }
        } else {
            rapidDisconnectCount = 0
        }

        if autoStartBlocked {
            stopDriver(failure: desc)
        } else {
            log("Transfer queue stopped (\(desc)); attempting automatic driver restart")
            stopDriver(restart: true)
        }
    }

    // MARK: - Smart DisplayLink Cold/Warm Handoff

    private func isHandoffActive(_ token: UUID) -> Bool {
        !Task.isCancelled && activeHandoffToken == token && !isTerminating && !isSleeping && !dockServices.isEmpty
    }

    private func cancelHandoff() {
        activeHandoffToken = nil
        handoffTask?.cancel()
        handoffTask = nil
    }

    private func runningDisplayLinkApps() -> [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: DisplayLinkHandoffPolicy.bundleIdentifier)
            .filter { !$0.isTerminated }
    }

    private func displayLinkAppURL() -> URL? {
        if let resolved = NSWorkspace.shared.urlForApplication(withBundleIdentifier: DisplayLinkHandoffPolicy.bundleIdentifier) {
            return resolved
        }
        let fallback = URL(fileURLWithPath: DisplayLinkHandoffPolicy.defaultApplicationPath)
        return FileManager.default.fileExists(atPath: fallback.path) ? fallback : nil
    }

    private func savedWarmBootEpoch(forSerial serial: String?) -> TimeInterval? {
        guard let serial, !serial.isEmpty else { return nil }
        let dict = UserDefaults.standard.dictionary(forKey: Self.warmBootEpochsDefaultsKey) as? [String: Double]
        return dict?[serial]
    }

    private func recordWarmBootEpoch(serial: String?, bootEpoch: TimeInterval?) {
        guard let serial, !serial.isEmpty, let bootEpoch else { return }
        var dict = (UserDefaults.standard.dictionary(forKey: Self.warmBootEpochsDefaultsKey) as? [String: Double]) ?? [:]
        dict[serial] = bootEpoch
        UserDefaults.standard.set(dict, forKey: Self.warmBootEpochsDefaultsKey)
    }

    private func currentDockOwner() async -> DockOwnerProbe {
        let pid = options.productID
        return await Task.detached(priority: .utility) {
            do {
                let devices = try inspectDisplayLinkDevices(productID: pid)
                guard let device = devices.first else {
                    return .unavailable
                }
                if let owner = device.exclusiveOwner, !owner.isEmpty {
                    return .owned(owner)
                }
                return .free
            } catch {
                return .unavailable
            }
        }.value
    }

    private func currentDockSerial() async -> String? {
        let pid = options.productID
        return await Task.detached(priority: .utility) {
            (try? inspectDisplayLinkDevices(productID: pid))?.first?.serialNumber
        }.value
    }

    private func beginDisplayLinkHandoff(
        mode: HandoffMode,
        requestPermission: Bool = false,
        settleBeforeLaunchMs: UInt64 = 0
    ) {
        guard !isTerminating, !isSleeping, !dockServices.isEmpty else { return }
        attachTask?.cancel()
        attachTask = nil
        cancelHandoff()
        lastDriverStartedAtNs = nil
        let token = UUID()
        activeHandoffToken = token
        let initialStatus = mode == .alreadyRunning
            ? "Checking DisplayLink Manager..."
            : "Cold dock detected — preparing DisplayLink..."
        state = .handoff(status: initialStatus)
        refreshUI()

        handoffTask = Task { [weak self] in
            guard let self else { return }
            await self.runDisplayLinkHandoff(
                token: token,
                mode: mode,
                requestPermission: requestPermission,
                settleBeforeLaunchMs: settleBeforeLaunchMs
            )
        }
    }

    private func runDisplayLinkHandoff(
        token: UUID,
        mode: HandoffMode,
        requestPermission: Bool,
        settleBeforeLaunchMs: UInt64
    ) async {
        defer {
            if activeHandoffToken == token {
                handoffTask = nil
                activeHandoffToken = nil
            }
        }

        // Always release our own USB handle cleanly before DisplayLink Manager touches Interface 0.
        if driver != nil || lifecycleTask != nil {
            stopDriver(restart: false)
            await lifecycleTask?.value
            guard isHandoffActive(token) else { return }
        }
        guard isHandoffActive(token) else { return }

        if mode == .coldBoot && settleBeforeLaunchMs > 0 {
            try? await Task.sleep(nanoseconds: settleBeforeLaunchMs * 1_000_000)
            guard isHandoffActive(token) else { return }
        }
        pendingColdHandoffUntilNs = nil

        switch mode {
        case .alreadyRunning:
            let apps = runningDisplayLinkApps()
            if !apps.isEmpty {
                let newestLaunch = apps.compactMap(\.launchDate).max()
                let waitSeconds = DisplayLinkHandoffPolicy.warmWaitRemaining(
                    displayLinkLaunchedAt: newestLaunch,
                    dockConnectedAt: dockConnectedAt,
                    now: Date()
                )
                if waitSeconds <= 0.1 {
                    log("DisplayLink Manager already warm — handing off immediately")
                    state = .handoff(status: "DisplayLink already warm — handing off...")
                    refreshUI()
                } else {
                    log(String(format: "DisplayLink Manager still warming dock; waiting %.1fs before handoff", waitSeconds))
                    let ok = await waitWithCountdown(
                        token: token,
                        seconds: waitSeconds,
                        prefix: "Warming dock via DisplayLink"
                    )
                    guard ok, isHandoffActive(token) else { return }
                }
            } else {
                state = .handoff(status: "Waiting for USB Interface 0...")
                refreshUI()
            }

        case .coldBoot:
            guard let appURL = displayLinkAppURL() else {
                let message = "Cold dock detected, but DisplayLink Manager.app is not installed"
                log(message)
                if activeHandoffToken == token {
                    handoffTask = nil
                    activeHandoffToken = nil
                }
                state = .failed(message)
                refreshUI()
                return
            }

            state = .handoff(status: "Launching DisplayLink Manager (cold dock)...")
            refreshUI()
            log("Launching \(appURL.path) in background for 4s cold-dock unlock")
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            config.hides = true
            do {
                _ = try await NSWorkspace.shared.openApplication(at: appURL, configuration: config)
            } catch {
                guard isHandoffActive(token) else { return }
                let message = "Failed to launch DisplayLink Manager: \(error.localizedDescription)"
                log(message)
                if activeHandoffToken == token {
                    handoffTask = nil
                    activeHandoffToken = nil
                }
                state = .failed(message)
                refreshUI()
                return
            }
            guard isHandoffActive(token) else { return }

            // Wait up to 6s for DisplayLink Manager to claim USB Interface 0 before starting the 4s warm timer.
            state = .handoff(status: "Waiting for DisplayLink to claim dock...")
            refreshUI()
            let claimDeadlineNs = DispatchTime.now().uptimeNanoseconds + 6_000_000_000
            var claimed = false
            while DispatchTime.now().uptimeNanoseconds < claimDeadlineNs {
                guard isHandoffActive(token) else { return }
                let ownerProbe = await currentDockOwner()
                guard isHandoffActive(token) else { return }
                if case let .owned(owner) = ownerProbe, DisplayLinkHandoffPolicy.isDisplayLinkOwner(owner) {
                    claimed = true
                    log("DisplayLink Manager claimed USB Interface 0 (\(owner))")
                    break
                }
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard isHandoffActive(token) else { return }
            }
            if !claimed {
                log("DisplayLink Manager did not report USB Interface 0 ownership within 6s; continuing warm window")
            }

            let ok = await waitWithCountdown(
                token: token,
                seconds: DisplayLinkHandoffPolicy.defaultWarmDuration,
                prefix: "Warming cold dock via DisplayLink"
            )
            guard ok, isHandoffActive(token) else { return }
        }

        // Quit DisplayLink Manager cleanly and poll until the process exits and USB Interface 0 is free.
        state = .handoff(status: "Quitting DisplayLink Manager...")
        refreshUI()
        let released = await terminateDisplayLinkAndWaitForRelease(token: token)
        guard isHandoffActive(token) else { return }

        guard released else {
            let ownerProbe = await currentDockOwner()
            guard isHandoffActive(token) else { return }
            let owner: String
            switch ownerProbe {
            case let .owned(name):
                owner = name
            case .free, .unavailable:
                owner = "DisplayLink Manager"
            }
            log("Timed out waiting for \(owner) to release USB Interface 0")
            if activeHandoffToken == token {
                handoffTask = nil
                activeHandoffToken = nil
            }
            state = .dockBusy(owner: owner)
            refreshUI()
            return
        }

        // Brief settle after Interface 0 closes before opening macLink's IOKit session.
        state = .handoff(status: "Handing off to macLink...")
        refreshUI()
        try? await Task.sleep(nanoseconds: 300_000_000)
        guard isHandoffActive(token) else { return }

        if activeHandoffToken == token {
            handoffTask = nil
            activeHandoffToken = nil
        }
        dockConnectedAt = nil
        pendingColdHandoffUntilNs = nil
        log("DisplayLink Manager released USB Interface 0; starting macLink")
        startDriver(requestPermission: requestPermission)
    }

    private func waitWithCountdown(token: UUID, seconds: TimeInterval, prefix: String) async -> Bool {
        let durationNs = UInt64(max(0, seconds) * 1_000_000_000)
        let deadlineNs = DispatchTime.now().uptimeNanoseconds &+ durationNs
        var lastShownWhole = -1
        while true {
            guard isHandoffActive(token) else { return false }
            let nowNs = DispatchTime.now().uptimeNanoseconds
            if nowNs >= deadlineNs { return true }
            let remainingNs = deadlineNs - nowNs
            let remainingSeconds = Double(remainingNs) / 1_000_000_000.0
            let whole = max(1, Int(ceil(remainingSeconds)))
            if whole != lastShownWhole {
                lastShownWhole = whole
                state = .handoff(status: "\(prefix) (\(whole)s)...")
                refreshUI()
            }
            let stepNs = min(250_000_000, remainingNs)
            try? await Task.sleep(nanoseconds: stepNs)
            guard isHandoffActive(token) else { return false }
        }
    }

    private final class ProcessQuitState: @unchecked Sendable {
        private let lock = NSLock()
        private var launched = false
        private var cancelled = false
        private var resumed = false
        let process: Process

        init(process: Process) {
            self.process = process
        }

        func launchOrSkip() -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard !cancelled else { return false }
            do {
                try process.run()
                launched = true
                return true
            } catch {
                return false
            }
        }

        func claimResume() -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard !resumed else { return false }
            resumed = true
            return true
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let shouldTerminate = launched
            lock.unlock()
            if shouldTerminate, process.isRunning {
                process.terminate()
            }
        }
    }

    private nonisolated static func launchAppleScriptDisplayLinkQuit() -> Task<Void, Never> {
        Task.detached(priority: .utility) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            proc.arguments = [
                "-e",
                "if application id \"\(DisplayLinkHandoffPolicy.bundleIdentifier)\" is running then "
                    + "tell application id \"\(DisplayLinkHandoffPolicy.bundleIdentifier)\" to quit"
            ]
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice

            let quitState = ProcessQuitState(process: proc)

            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    proc.terminationHandler = { _ in
                        if quitState.claimResume() {
                            continuation.resume()
                        }
                    }

                    if !quitState.launchOrSkip() {
                        proc.terminationHandler = nil
                        if quitState.claimResume() {
                            continuation.resume()
                        }
                    }
                }
            } onCancel: {
                quitState.cancel()
            }
        }
    }

    private func terminateDisplayLinkAndWaitForRelease(token: UUID) async -> Bool {
        var terminatedPIDs = Set<pid_t>()

        func terminateNewProcesses() -> [NSRunningApplication] {
            let running = runningDisplayLinkApps()
            let unrequested = running.filter { !terminatedPIDs.contains($0.processIdentifier) }
            if !unrequested.isEmpty {
                let verb = terminatedPIDs.isEmpty ? "Sending quit to" : "Sending quit to respawned"
                log("\(verb) DisplayLink Manager (\(unrequested.count) process(es))")
                for app in unrequested {
                    terminatedPIDs.insert(app.processIdentifier)
                    app.terminate()
                }
            }
            return running
        }

        _ = terminateNewProcesses()

        let startNs = DispatchTime.now().uptimeNanoseconds
        let deadlineNs = startNs + 5_000_000_000
        let fallbackAtNs = startNs + 1_500_000_000
        var appleScriptTask: Task<Void, Never>?
        defer { appleScriptTask?.cancel() }

        while DispatchTime.now().uptimeNanoseconds < deadlineNs {
            guard isHandoffActive(token) else { return false }
            let stillRunning = terminateNewProcesses()
            let ownerProbe = await currentDockOwner()
            guard isHandoffActive(token) else { return false }
            if stillRunning.isEmpty, ownerProbe == .free {
                return true
            }
            if !stillRunning.isEmpty,
               appleScriptTask == nil,
               DispatchTime.now().uptimeNanoseconds >= fallbackAtNs {
                log("DisplayLink Manager still running after terminate(); sending AppleScript quit")
                appleScriptTask = Self.launchAppleScriptDisplayLinkQuit()
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard isHandoffActive(token) else { return false }
        }
        let stillRunning = terminateNewProcesses()
        let ownerProbe = await currentDockOwner()
        guard isHandoffActive(token) else { return false }
        return stillRunning.isEmpty && ownerProbe == .free
    }

    private func updateMetrics() {
        guard let driver else { return }
        if let error = driver.lastCaptureError {
            handleCaptureError(error, from: driver)
            return
        }
        let nowNs = DispatchTime.now().uptimeNanoseconds
        if let startedAtNs = lastDriverStartedAtNs,
           nowNs >= startedAtNs,
           nowNs - startedAtNs >= 10_000_000_000 {
            rapidDisconnectCount = 0
        }
        let m = driver.metrics
        let elapsedNs = nowNs >= lastMetricsSampleNs ? (nowNs - lastMetricsSampleNs) : 0
        let dt = max(0.001, Double(elapsedNs) / 1_000_000_000.0)
        let deltaBytes = max(0, m.bytesSent - lastBytesSent)
        let deltaFrames = max(0, m.framesSent - lastFramesSent)
        let mbps = Double(deltaBytes) / (1024.0 * 1024.0) / dt
        let recentFPS = Double(deltaFrames) / dt
        lastBytesSent = m.bytesSent
        lastFramesSent = m.framesSent
        lastMetricsSampleNs = nowNs

        if let err = driver.lastTransferError {
            handleTransferError(err, from: driver)
        } else {
            if !loggedFirstFrame && m.framesSent > 0 {
                loggedFirstFrame = true
                handoffGate.markStreamingActive()
                recordWarmBootEpoch(
                    serial: driver.detectedSerialNumber ?? activeDockSerial,
                    bootEpoch: driver.detectedBootEpoch
                )
                log(String(
                    format: "Streaming active: framesSent=%lld bytesSent=%lld enc=%.1fms usb=%.1fms",
                    Int64(m.framesSent), Int64(m.bytesSent), m.lastEncodeMs, m.lastUSBMs
                ))
            }
            let sample = TelemetrySample(
                fps: recentFPS,
                megabytesPerSecond: mbps,
                encodeMs: m.lastEncodeMs,
                usbMs: m.lastUSBMs,
                framesDropped: m.framesDropped,
                totalBytesSent: m.bytesSent
            )
            telemetryHistory.append(sample)
            let targetFPS: Double
            if case let .running(_, timing) = state {
                targetFPS = Double(timing.refreshRateHz)
            } else {
                targetFPS = 60
            }
            telemetryView.update(history: telemetryHistory, targetFPS: targetFPS)
            metricsMenuItem.title = String(
                format: "%.1f fps · %.1f MB/s · enc %.1fms · usb %.1fms · drop %lld",
                recentFPS, mbps, m.lastEncodeMs, m.lastUSBMs, Int64(m.framesDropped)
            )
        }
    }

    private func resetLog() {
        fileLogger.reset()
    }

    private func log(_ line: String) {
        fileLogger.log(line)
    }
}

@main
enum MacLinkAppEntry {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let controller = MacLinkAppController()
        app.delegate = controller
        withExtendedLifetime(controller) {
            app.run()
        }
    }
}
