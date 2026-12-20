import XCTest
@testable import MacLinkCore

final class TelemetryHistoryTests: XCTestCase {
    func testRollingHistoryEvictsOldestAtCapacityAndSanitizesInputs() {
        var history = TelemetryHistory(capacity: 30)
        XCTAssertNil(history.latest)

        for idx in 1...35 {
            history.append(TelemetrySample(
                fps: Double(idx),
                megabytesPerSecond: Double(idx) * 0.5,
                encodeMs: 0.8,
                usbMs: 0.2,
                framesDropped: idx,
                totalBytesSent: idx * 1024
            ))
        }

        XCTAssertEqual(history.samples.count, 30)
        XCTAssertEqual(history.samples.first?.fps, 6.0)
        XCTAssertEqual(history.latest?.fps, 35.0)

        history.append(TelemetrySample(
            fps: .nan,
            megabytesPerSecond: -.infinity,
            encodeMs: -3.0,
            usbMs: .infinity,
            framesDropped: -5,
            totalBytesSent: -100
        ))
        XCTAssertEqual(history.latest?.fps, 0)
        XCTAssertEqual(history.latest?.megabytesPerSecond, 0)
        XCTAssertEqual(history.latest?.encodeMs, 0)
        XCTAssertEqual(history.latest?.usbMs, 0)
        XCTAssertEqual(history.latest?.framesDropped, 0)
        XCTAssertEqual(history.latest?.totalBytesSent, 0)

        history.reset()
        XCTAssertTrue(history.samples.isEmpty)
    }

    func testNiceAxisUpperBoundUsesStableDecadeSteps() {
        XCTAssertEqual(TelemetryHistory.niceAxisUpperBound(maxValue: 0, minimum: 60), 60, accuracy: 0.001)
        XCTAssertEqual(TelemetryHistory.niceAxisUpperBound(maxValue: 100, minimum: 60), 100, accuracy: 0.001)
        XCTAssertEqual(TelemetryHistory.niceAxisUpperBound(maxValue: 12.4, minimum: 5), 15, accuracy: 0.001)
        XCTAssertEqual(TelemetryHistory.niceAxisUpperBound(maxValue: 26.0, minimum: 10), 30, accuracy: 0.001)
        XCTAssertEqual(TelemetryHistory.niceAxisUpperBound(maxValue: 0.9, minimum: 5), 5, accuracy: 0.001)
        XCTAssertEqual(TelemetryHistory.niceAxisUpperBound(maxValue: .nan, minimum: 10), 10, accuracy: 0.001)
    }

    func testFormatBytesScalesUnitsCleanly() {
        XCTAssertEqual(TelemetryHistory.formatBytes(0), "0 B")
        XCTAssertEqual(TelemetryHistory.formatBytes(512), "512 B")
        XCTAssertEqual(TelemetryHistory.formatBytes(2048), "2 KB")
        XCTAssertEqual(TelemetryHistory.formatBytes(25 * 1024 * 1024), "25.0 MB")
        XCTAssertEqual(TelemetryHistory.formatBytes(2 * 1024 * 1024 * 1024), "2.00 GB")
    }
}
