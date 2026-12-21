import AcousticDSP
import SwiftUI

/// Pure SwiftUI Canvas dual-curve visualizer (before vs measured after) with zero jargon in main mode.
public struct FrequencyCurveView: View {
    public let beforeCurve: FrequencyResponseCurve
    public let afterCurve: FrequencyResponseCurve
    public let height: CGFloat
    public let showZoneLabels: Bool

    public init(
        beforeCurve: FrequencyResponseCurve,
        afterCurve: FrequencyResponseCurve,
        height: CGFloat = DesignTokens.curveCanvasHeight,
        showZoneLabels: Bool = true
    ) {
        self.beforeCurve = beforeCurve
        self.afterCurve = afterCurve
        self.height = height
        self.showZoneLabels = showZoneLabels
    }

    public var body: some View {
        VStack(spacing: 8) {
            Canvas { context, size in
                drawCurves(in: &context, size: size)
            }
            .frame(height: height)
            .background(
                RoundedRectangle(cornerRadius: DesignTokens.smallCornerRadius, style: .continuous)
                    .fill(DesignTokens.surfaceControl.opacity(0.45))
            )

            if showZoneLabels {
                HStack(spacing: 0) {
                    Text("超低音")
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text("易轰头低音")
                        .frame(maxWidth: .infinity, alignment: .center)
                    Text("温暖低音")
                        .frame(maxWidth: .infinity, alignment: .center)
                    Text("人声与高频原味保留")
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                .font(DesignTokens.fontCaption)
                .foregroundStyle(DesignTokens.textSecondary)
            }
        }
    }

    private func drawCurves(in context: inout GraphicsContext, size: CGSize) {
        let insetX: CGFloat = 10
        let insetTop: CGFloat = 14
        let insetBottom: CGFloat = 14
        let plotRect = CGRect(
            x: insetX,
            y: insetTop,
            width: max(1, size.width - insetX * 2),
            height: max(1, size.height - insetTop - insetBottom)
        )

        let minFreq = 20.0
        let maxFreq = 20_000.0
        let minDB = -8.0
        let maxDB = 11.0

        func xPos(for freq: Double) -> CGFloat {
            let clamped = max(minFreq, min(maxFreq, freq))
            let t = (log10(clamped) - log10(minFreq)) / (log10(maxFreq) - log10(minFreq))
            return plotRect.minX + CGFloat(t) * plotRect.width
        }

        func yPos(for db: Double) -> CGFloat {
            let clamped = max(minDB, min(maxDB, db))
            let t = (clamped - minDB) / (maxDB - minDB)
            return plotRect.maxY - CGFloat(t) * plotRect.height
        }

        // Subtle baseline & 300 Hz visual transition divider
        let zeroY = yPos(for: 0.0)
        var zeroPath = Path()
        zeroPath.move(to: CGPoint(x: plotRect.minX, y: zeroY))
        zeroPath.addLine(to: CGPoint(x: plotRect.maxX, y: zeroY))
        context.stroke(
            zeroPath,
            with: .color(DesignTokens.strokeSubtle),
            style: StrokeStyle(lineWidth: 0.75, dash: [3, 3])
        )

        let x300 = xPos(for: 300.0)
        var splitPath = Path()
        splitPath.move(to: CGPoint(x: x300, y: plotRect.minY))
        splitPath.addLine(to: CGPoint(x: x300, y: plotRect.maxY))
        context.stroke(
            splitPath,
            with: .color(DesignTokens.strokeSubtle),
            style: StrokeStyle(lineWidth: 0.75, dash: [2, 4])
        )

        let sampleCount = 96
        var pointsA: [CGPoint] = []
        var pointsB: [CGPoint] = []
        var freqs: [Double] = []
        pointsA.reserveCapacity(sampleCount)
        pointsB.reserveCapacity(sampleCount)
        freqs.reserveCapacity(sampleCount)

        for i in 0..<sampleCount {
            let ratio = Double(i) / Double(sampleCount - 1)
            let freq = minFreq * pow(maxFreq / minFreq, ratio)
            let dbA = beforeCurve.magnitudeDB(at: freq) ?? 0.0
            let dbB = afterCurve.magnitudeDB(at: freq) ?? 0.0
            freqs.append(freq)
            pointsA.append(CGPoint(x: xPos(for: freq), y: yPos(for: dbA)))
            pointsB.append(CGPoint(x: xPos(for: freq), y: yPos(for: dbB)))
        }

        // Soft vertical gradient fill ONLY where 20-300 Hz and H_A > H_B
        var fillPath = Path()
        var inCutRegion = false
        var regionUpper: [CGPoint] = []
        var regionLower: [CGPoint] = []

        func flushCutRegion() {
            guard regionUpper.count >= 2 else {
                regionUpper.removeAll()
                regionLower.removeAll()
                return
            }
            fillPath.move(to: regionUpper[0])
            for pt in regionUpper.dropFirst() {
                fillPath.addLine(to: pt)
            }
            for pt in regionLower.reversed() {
                fillPath.addLine(to: pt)
            }
            fillPath.closeSubpath()
            regionUpper.removeAll()
            regionLower.removeAll()
        }

        for i in 0..<sampleCount {
            let f = freqs[i]
            let isCut = f <= 300.0 && pointsA[i].y < pointsB[i].y - 0.5
            if isCut {
                inCutRegion = true
                regionUpper.append(pointsA[i])
                regionLower.append(pointsB[i])
            } else if inCutRegion {
                inCutRegion = false
                flushCutRegion()
            }
        }
        if inCutRegion {
            flushCutRegion()
        }

        context.fill(
            fillPath,
            with: .linearGradient(
                Gradient(colors: [
                    DesignTokens.accentBefore.opacity(0.20),
                    DesignTokens.accentCalibrated.opacity(0.06),
                ]),
                startPoint: CGPoint(x: plotRect.minX, y: plotRect.minY),
                endPoint: CGPoint(x: plotRect.minX, y: plotRect.maxY)
            )
        )

        // Before curve H_A (1.75pt dashed, 0.85 opacity)
        let pathA = smoothPath(through: pointsA)
        context.stroke(
            pathA,
            with: .color(DesignTokens.accentBefore.opacity(0.85)),
            style: StrokeStyle(lineWidth: 1.75, lineCap: .round, lineJoin: .round, dash: [5, 3])
        )

        // After curve H_B (2.5pt solid round cap)
        let pathB = smoothPath(through: pointsB)
        context.stroke(
            pathB,
            with: .color(DesignTokens.accentCalibrated),
            style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round)
        )
    }

    private func smoothPath(through points: [CGPoint]) -> Path {
        var path = Path()
        guard let first = points.first else { return path }
        path.move(to: first)
        guard points.count > 1 else { return path }
        for i in 1..<points.count {
            let prev = points[i - 1]
            let curr = points[i]
            let mid = CGPoint(x: (prev.x + curr.x) * 0.5, y: (prev.y + curr.y) * 0.5)
            path.addQuadCurve(to: mid, control: prev)
        }
        if let last = points.last {
            path.addLine(to: last)
        }
        return path
    }
}

/// Expandable technical details drawer (collapsed by default so main UI stays 100% jargon-free).
public struct ProCurveDetailsView: View {
    public let report: ClosedLoopVerificationReport
    public let activePreset: FilterPreset?

    public init(report: ClosedLoopVerificationReport, activePreset: FilterPreset?) {
        self.report = report
        self.activePreset = activePreset
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Full log-axis + dB grid chart
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("完整对数频响（20 Hz – 20 kHz / ±12 dB）")
                        .font(DesignTokens.fontCaptionMedium)
                        .foregroundStyle(DesignTokens.textSecondary)
                    Spacer()
                    Text("闭环复测 \(report.convergedRounds) 轮")
                        .font(DesignTokens.fontCaption)
                        .monospacedDigit()
                        .foregroundStyle(DesignTokens.accentCalibrated)
                }

                Canvas { context, size in
                    drawProGridAndCurves(in: &context, size: size)
                }
                .frame(height: 120)
                .background(
                    RoundedRectangle(cornerRadius: DesignTokens.smallCornerRadius, style: .continuous)
                        .fill(DesignTokens.surfaceControl.opacity(0.5))
                )

                HStack {
                    ForEach(["20 Hz", "63 Hz", "150 Hz", "300 Hz", "1 kHz", "5 kHz", "20 kHz"], id: \.self) { label in
                        Text(label)
                            .font(.system(size: 11))
                            .monospacedDigit()
                            .foregroundStyle(DesignTokens.textSecondary)
                        if label != "20 kHz" {
                            Spacer()
                        }
                    }
                }
            }

            // Summary metrics
            HStack(spacing: 12) {
                metricPill(
                    title: "主峰削减",
                    value: String(format: "%.1f dB @ %.0f Hz", report.effectivePeakReductionDB, report.primaryPeakFrequencyHz)
                )
                metricPill(
                    title: "低频标准差",
                    value: String(format: "%.1f → %.1f dB", report.stdDevBeforeDB, report.stdDevAfterDB)
                )
                metricPill(
                    title: "中高频偏移",
                    value: String(format: "%.2f dB", report.midHighDeltaDB)
                )
            }

            // Filter sections table
            if let sections = activePreset?.sections, !sections.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("最小相位削峰滤波器参数（Biquad PEQ）")
                        .font(DesignTokens.fontCaptionMedium)
                        .foregroundStyle(DesignTokens.textSecondary)

                    HStack {
                        Text("段位").frame(width: 44, alignment: .leading)
                        Text("中心频率").frame(maxWidth: .infinity, alignment: .leading)
                        Text("增益").frame(maxWidth: .infinity, alignment: .trailing)
                        Text("Q 值").frame(width: 56, alignment: .trailing)
                    }
                    .font(DesignTokens.fontCaptionMedium)
                    .foregroundStyle(DesignTokens.textSecondary)

                    ForEach(Array(sections.enumerated()), id: \.element.id) { index, section in
                        HStack {
                            Text("#\(index + 1)").frame(width: 44, alignment: .leading)
                            Text(String(format: "%.1f Hz", section.frequencyHz)).frame(maxWidth: .infinity, alignment: .leading)
                            Text(String(format: "%.1f dB", section.gainDB)).frame(maxWidth: .infinity, alignment: .trailing)
                            Text(String(format: "%.2f", section.q)).frame(width: 56, alignment: .trailing)
                        }
                        .font(DesignTokens.fontCaption)
                        .monospacedDigit()
                        .foregroundStyle(DesignTokens.textPrimary)
                        .padding(.vertical, 2)
                    }
                }
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: DesignTokens.smallCornerRadius, style: .continuous)
                        .fill(DesignTokens.surfaceControl.opacity(0.4))
                )
            }
        }
        .padding(.top, 8)
    }

    private func metricPill(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(DesignTokens.textSecondary)
            Text(value)
                .font(DesignTokens.fontCaptionMedium)
                .monospacedDigit()
                .foregroundStyle(DesignTokens.textPrimary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.smallCornerRadius, style: .continuous)
                .fill(DesignTokens.surfaceControl.opacity(0.45))
        )
    }

    private func drawProGridAndCurves(in context: inout GraphicsContext, size: CGSize) {
        let leftMargin: CGFloat = 34
        let rect = CGRect(x: leftMargin, y: 8, width: max(1, size.width - leftMargin - 8), height: max(1, size.height - 16))
        let minFreq = 20.0
        let maxFreq = 20_000.0
        let minDB = -12.0
        let maxDB = 12.0

        func xPos(_ f: Double) -> CGFloat {
            let t = (log10(max(minFreq, min(maxFreq, f))) - log10(minFreq)) / (log10(maxFreq) - log10(minFreq))
            return rect.minX + CGFloat(t) * rect.width
        }

        func yPos(_ db: Double) -> CGFloat {
            let t = (max(minDB, min(maxDB, db)) - minDB) / (maxDB - minDB)
            return rect.maxY - CGFloat(t) * rect.height
        }

        for db in [-12.0, -6.0, 0.0, 6.0, 12.0] {
            let y = yPos(db)
            var line = Path()
            line.move(to: CGPoint(x: rect.minX, y: y))
            line.addLine(to: CGPoint(x: rect.maxX, y: y))
            context.stroke(line, with: .color(DesignTokens.strokeSubtle), lineWidth: db == 0 ? 1.0 : 0.5)
            let label = Text(String(format: "%+.0f", db))
                .font(.system(size: 9.5).monospacedDigit())
                .foregroundStyle(DesignTokens.textSecondary)
            context.draw(label, at: CGPoint(x: 16, y: y))
        }

        func curvePath(_ curve: FrequencyResponseCurve) -> Path {
            var p = Path()
            let n = 80
            for i in 0..<n {
                let f = minFreq * pow(maxFreq / minFreq, Double(i) / Double(n - 1))
                let pt = CGPoint(x: xPos(f), y: yPos(curve.magnitudeDB(at: f) ?? 0))
                if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
            }
            return p
        }

        context.stroke(
            curvePath(report.targetCurve),
            with: .color(DesignTokens.textSecondary.opacity(0.6)),
            style: StrokeStyle(lineWidth: 1.0, dash: [3, 3])
        )
        context.stroke(
            curvePath(report.H_A_avg),
            with: .color(DesignTokens.accentBefore.opacity(0.85)),
            lineWidth: 1.5
        )
        context.stroke(
            curvePath(report.H_B_est),
            with: .color(DesignTokens.accentCalibrated),
            lineWidth: 2.0
        )
    }
}
