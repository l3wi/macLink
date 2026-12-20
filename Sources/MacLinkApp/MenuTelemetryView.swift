import AppKit
import Foundation
import MacLinkCore

/// Compact dual-Y-axis 30-second live telemetry view hosted inside an `NSMenuItem`.
@MainActor
final class MenuTelemetryView: NSView {
    private static let viewWidth: CGFloat = 296
    private static let viewHeight: CGFloat = 158

    private var history = TelemetryHistory(capacity: 30)
    private var targetFPS: Double = 60

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: NSRect(x: 0, y: 0, width: Self.viewWidth, height: Self.viewHeight))
        autoresizingMask = []
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(history: TelemetryHistory, targetFPS: Double) {
        self.history = history
        self.targetFPS = targetFPS.isFinite && targetFPS > 0 ? targetFPS : 60
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        let padX: CGFloat = 14
        let contentW = bounds.width - padX * 2
        let latest = history.latest

        // Chart 1 (Top): Pipeline Latency (Left Y: Encode ms, Right Y: USB ms)
        let encValues = history.samples.map(\.encodeMs)
        let usbValues = history.samples.map(\.usbMs)
        let encMax = TelemetryHistory.niceAxisUpperBound(
            maxValue: encValues.max() ?? 0,
            minimum: 5
        )
        let usbMax = TelemetryHistory.niceAxisUpperBound(
            maxValue: usbValues.max() ?? 0,
            minimum: 5
        )
        let encLabel = String(format: "Enc %.1f ms", latest?.encodeMs ?? 0)
        let usbLabel = String(format: "USB %.1f ms", latest?.usbMs ?? 0)

        drawDualAxisChart(
            in: NSRect(x: padX, y: 6, width: contentW, height: 64),
            leftTitle: encLabel,
            rightTitle: usbLabel,
            leftSeries: encValues,
            rightSeries: usbValues,
            leftMax: encMax,
            rightMax: usbMax,
            leftMaxText: formatAxisTick(encMax, decimals: encMax < 5 ? 1 : 0),
            rightMaxText: formatAxisTick(usbMax, decimals: usbMax < 5 ? 1 : 0),
            leftColor: .systemOrange,
            rightColor: .systemPurple
        )

        // Chart 2 (Bottom): Throughput (Left Y: FPS, Right Y: MB/s)
        let fpsValues = history.samples.map(\.fps)
        let mbpsValues = history.samples.map(\.megabytesPerSecond)
        let fpsMax = TelemetryHistory.niceAxisUpperBound(
            maxValue: max(fpsValues.max() ?? 0, targetFPS),
            minimum: 60
        )
        let mbpsMax = TelemetryHistory.niceAxisUpperBound(
            maxValue: mbpsValues.max() ?? 0,
            minimum: 10
        )
        let fpsLabel = String(format: "%.1f fps", latest?.fps ?? 0)
        let mbpsLabel = String(format: "%.1f MB/s", latest?.megabytesPerSecond ?? 0)

        drawDualAxisChart(
            in: NSRect(x: padX, y: 76, width: contentW, height: 64),
            leftTitle: fpsLabel,
            rightTitle: mbpsLabel,
            leftSeries: fpsValues,
            rightSeries: mbpsValues,
            leftMax: fpsMax,
            rightMax: mbpsMax,
            leftMaxText: formatAxisTick(fpsMax, decimals: 0),
            rightMaxText: formatAxisTick(mbpsMax, decimals: mbpsMax < 10 ? 1 : 0),
            leftColor: .systemBlue,
            rightColor: .systemGreen
        )

        // Footer: rolling window + drop count + cumulative bytes transferred
        let footerY: CGFloat = 143
        let footerFont = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .regular)
        let footerAttrs: [NSAttributedString.Key: Any] = [
            .font: footerFont,
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        ("Last \(history.capacity)s" as NSString).draw(at: NSPoint(x: padX, y: footerY), withAttributes: footerAttrs)

        let dropped = latest?.framesDropped ?? 0
        let totalText = TelemetryHistory.formatBytes(latest?.totalBytesSent ?? 0)
        let summary = "Drop \(dropped) · \(totalText)" as NSString
        let summarySize = summary.size(withAttributes: footerAttrs)
        summary.draw(
            at: NSPoint(x: bounds.width - padX - summarySize.width, y: footerY),
            withAttributes: footerAttrs
        )
    }

    private func drawDualAxisChart(
        in rect: NSRect,
        leftTitle: String,
        rightTitle: String,
        leftSeries: [Double],
        rightSeries: [Double],
        leftMax: Double,
        rightMax: Double,
        leftMaxText: String,
        rightMaxText: String,
        leftColor: NSColor,
        rightColor: NSColor
    ) {
        let headerH: CGFloat = 15
        let headerFont = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        let headerAttrs: [NSAttributedString.Key: Any] = [
            .font: headerFont,
            .foregroundColor: NSColor.labelColor
        ]

        // Left legend dot + value
        let dotSize: CGFloat = 6
        let dotY = rect.minY + 4
        leftColor.setFill()
        NSBezierPath(ovalIn: NSRect(x: rect.minX, y: dotY, width: dotSize, height: dotSize)).fill()
        (leftTitle as NSString).draw(
            at: NSPoint(x: rect.minX + dotSize + 4, y: rect.minY),
            withAttributes: headerAttrs
        )

        // Right value + legend dot
        let rightStr = rightTitle as NSString
        let rightSize = rightStr.size(withAttributes: headerAttrs)
        rightColor.setFill()
        NSBezierPath(ovalIn: NSRect(x: rect.maxX - dotSize, y: dotY, width: dotSize, height: dotSize)).fill()
        rightStr.draw(
            at: NSPoint(x: rect.maxX - dotSize - 4 - rightSize.width, y: rect.minY),
            withAttributes: headerAttrs
        )

        // Transparent plot region with subtle top/mid/baseline guides (no gray card fill)
        let boxRect = NSRect(x: rect.minX, y: rect.minY + headerH, width: rect.width, height: rect.height - headerH)

        // Reserve narrow left/right gutters for each Y-axis labels
        let axisGutter: CGFloat = 24
        let plotRect = NSRect(
            x: boxRect.minX + axisGutter,
            y: boxRect.minY + 4,
            width: max(10, boxRect.width - axisGutter * 2),
            height: max(8, boxRect.height - 8)
        )

        // Subtle baseline
        let baseline = NSBezierPath()
        baseline.move(to: NSPoint(x: plotRect.minX, y: plotRect.maxY))
        baseline.line(to: NSPoint(x: plotRect.maxX, y: plotRect.maxY))
        baseline.lineWidth = 0.75
        NSColor.separatorColor.withAlphaComponent(0.45).setStroke()
        baseline.stroke()

        // Subtle horizontal midpoint guide
        let midY = plotRect.minY + plotRect.height * 0.5
        let guide = NSBezierPath()
        guide.move(to: NSPoint(x: plotRect.minX, y: midY))
        guide.line(to: NSPoint(x: plotRect.maxX, y: midY))
        let pattern: [CGFloat] = [2, 2]
        guide.setLineDash(pattern, count: 2, phase: 0)
        guide.lineWidth = 0.5
        NSColor.separatorColor.withAlphaComponent(0.45).setStroke()
        guide.stroke()

        // Left Y-axis ticks (top max & bottom 0)
        let axisFont = NSFont.monospacedDigitSystemFont(ofSize: 8.0, weight: .regular)
        let leftAxisAttrs: [NSAttributedString.Key: Any] = [
            .font: axisFont,
            .foregroundColor: leftColor.withAlphaComponent(0.85)
        ]
        let rightAxisAttrs: [NSAttributedString.Key: Any] = [
            .font: axisFont,
            .foregroundColor: rightColor.withAlphaComponent(0.85)
        ]
        let topTickY = boxRect.minY + 2
        let bottomTickY = boxRect.maxY - 11

        drawAlignedText(
            leftMaxText,
            rightEdge: plotRect.minX - 3,
            y: topTickY,
            attributes: leftAxisAttrs
        )
        drawAlignedText(
            "0",
            rightEdge: plotRect.minX - 3,
            y: bottomTickY,
            attributes: leftAxisAttrs
        )
        (rightMaxText as NSString).draw(
            at: NSPoint(x: plotRect.maxX + 3, y: topTickY),
            withAttributes: rightAxisAttrs
        )
        ("0" as NSString).draw(
            at: NSPoint(x: plotRect.maxX + 3, y: bottomTickY),
            withAttributes: rightAxisAttrs
        )

        // Clip series cleanly inside plotRect
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: plotRect.insetBy(dx: -1, dy: -1)).addClip()
        drawSeries(leftSeries, maxValue: leftMax, in: plotRect, color: leftColor, fillUnder: true)
        drawSeries(rightSeries, maxValue: rightMax, in: plotRect, color: rightColor, fillUnder: false)
        NSGraphicsContext.restoreGraphicsState()
    }

    private func drawSeries(
        _ values: [Double],
        maxValue: Double,
        in plotRect: NSRect,
        color: NSColor,
        fillUnder: Bool
    ) {
        guard !values.isEmpty, maxValue > 0 else { return }
        let slots = max(2, history.capacity)
        let stepX = plotRect.width / CGFloat(slots - 1)
        let startSlot = slots - values.count

        func point(at index: Int) -> NSPoint {
            let clamped = min(maxValue, max(0, values[index]))
            let frac = CGFloat(clamped / maxValue)
            let x = plotRect.minX + CGFloat(startSlot + index) * stepX
            let y = plotRect.maxY - frac * plotRect.height
            return NSPoint(x: x, y: y)
        }

        if values.count == 1 {
            let p = point(at: 0)
            color.setFill()
            NSBezierPath(ovalIn: NSRect(x: p.x - 2, y: p.y - 2, width: 4, height: 4)).fill()
            return
        }

        let line = NSBezierPath()
        line.lineJoinStyle = .round
        line.lineCapStyle = .round
        line.lineWidth = 1.5

        let firstPt = point(at: 0)
        line.move(to: firstPt)
        for idx in 1..<values.count {
            line.line(to: point(at: idx))
        }

        if fillUnder {
            let fillPath = line.copy() as! NSBezierPath
            let lastPt = point(at: values.count - 1)
            fillPath.line(to: NSPoint(x: lastPt.x, y: plotRect.maxY))
            fillPath.line(to: NSPoint(x: firstPt.x, y: plotRect.maxY))
            fillPath.close()
            color.withAlphaComponent(0.11).setFill()
            fillPath.fill()
        }

        color.setStroke()
        line.stroke()
    }

    private func drawAlignedText(_ text: String, rightEdge: CGFloat, y: CGFloat, attributes: [NSAttributedString.Key: Any]) {
        let str = text as NSString
        let size = str.size(withAttributes: attributes)
        str.draw(at: NSPoint(x: rightEdge - size.width, y: y), withAttributes: attributes)
    }

    private func formatAxisTick(_ value: Double, decimals: Int) -> String {
        if decimals == 0 {
            return String(format: "%.0f", value)
        }
        return String(format: "%.\(decimals)f", value)
    }
}
