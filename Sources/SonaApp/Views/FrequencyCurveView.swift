import AcousticDSP
import SwiftUI

/// Relative dB normalization & adaptive Y-axis scaling for full-band room response plots.
public struct FrequencyCurvePlotScale: Sendable, Equatable {
    public let referenceDB: Double
    public let minDB: Double
    public let maxDB: Double

    public static func compute(
        beforeCurve: FrequencyResponseCurve,
        afterCurve: FrequencyResponseCurve,
        minimumHalfSpanDB: Double = 12.0
    ) -> FrequencyCurvePlotScale {
        let refDB = midbandReferenceDB(of: beforeCurve) ?? 0.0

        var normalizedValues: [Double] = []
        let sampleCount = 96
        let minFreq = 20.0
        let maxFreq = 20_000.0
        for i in 0..<sampleCount {
            let f = minFreq * pow(maxFreq / minFreq, Double(i) / Double(sampleCount - 1))
            guard f >= 35.0 && f <= 16_000.0 else { continue }
            if let a = beforeCurve.magnitudeDB(at: f), a.isFinite {
                let normA = a - refDB
                if normA >= -36.0 && normA <= 30.0 {
                    normalizedValues.append(normA)
                }
                if let bRaw = afterCurve.magnitudeDB(at: f), bRaw.isFinite {
                    let b = sanitizeAfterDB(bRaw, beforeDB: a, frequencyHz: f)
                    let normB = b - refDB
                    if normB >= -36.0 && normB <= 30.0 {
                        normalizedValues.append(normB)
                    }
                }
            }
        }

        guard !normalizedValues.isEmpty else {
            return FrequencyCurvePlotScale(referenceDB: refDB, minDB: -minimumHalfSpanDB, maxDB: minimumHalfSpanDB)
        }
        let sorted = normalizedValues.sorted()
        let p05 = sorted[max(0, Int(Double(sorted.count - 1) * 0.05))]
        let p95 = sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.95))]
        let maxPeak = sorted.last ?? 0.0
        let rawMax = max(minimumHalfSpanDB, ceil((max(p95, min(maxPeak, 24.0)) + 3.0) / 3.0) * 3.0)
        let rawMin = min(-minimumHalfSpanDB, floor((max(p05, -27.0) - 3.0) / 3.0) * 3.0)
        return FrequencyCurvePlotScale(
            referenceDB: refDB,
            minDB: max(-30.0, rawMin),
            maxDB: min(27.0, rawMax)
        )
    }

    public func normalizedDB(_ rawDB: Double) -> Double {
        rawDB - referenceDB
    }

    /// Protects legacy saved profiles whose high-frequency deep nulls caused H_B_est spikes.
    public static func sanitizeAfterDB(_ rawAfterDB: Double, beforeDB: Double, frequencyHz: Double) -> Double {
        guard rawAfterDB.isFinite else { return beforeDB }
        let delta = rawAfterDB - beforeDB
        if frequencyHz > 400.0 && abs(delta) > 15.0 {
            return beforeDB
        }
        if abs(delta) > 24.0 {
            return beforeDB + max(-24.0, min(18.0, delta))
        }
        return rawAfterDB
    }

    public static func midbandReferenceDB(of curve: FrequencyResponseCurve) -> Double? {
        let midVals = zip(curve.frequenciesHz, curve.magnitudesDB)
            .filter { $0.0 >= 300.0 && $0.0 <= 2_000.0 && $0.1.isFinite }
            .map(\.1)
            .sorted()
        if !midVals.isEmpty {
            return midVals[midVals.count / 2]
        }
        let allVals = curve.magnitudesDB.filter(\.isFinite).sorted()
        guard !allVals.isEmpty else { return nil }
        return allVals[allVals.count / 2]
    }
}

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
                GeometryReader { geo in
                    // Aligns with the 300 Hz dashed divider: log10(300/20) / log10(20000/20) ≈ 0.392
                    let splitRatio: CGFloat = 0.392
                    let lowWidth = max(120, geo.size.width * splitRatio)
                    HStack(spacing: 0) {
                        HStack(spacing: 4) {
                            Text("超低音")
                            Spacer(minLength: 2)
                            Text("易轰头低音")
                            Spacer(minLength: 2)
                            Text("温暖低音")
                        }
                        .frame(width: lowWidth)

                        Text("人声与高频原味保留")
                            .frame(maxWidth: .infinity, alignment: .center)
                    }
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .font(DesignTokens.fontCaption)
                    .foregroundStyle(DesignTokens.textSecondary)
                }
                .frame(height: 16)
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
        let scale = FrequencyCurvePlotScale.compute(
            beforeCurve: beforeCurve,
            afterCurve: afterCurve,
            minimumHalfSpanDB: 12.0
        )

        func xPos(for freq: Double) -> CGFloat {
            let clamped = max(minFreq, min(maxFreq, freq))
            let t = (log10(clamped) - log10(minFreq)) / (log10(maxFreq) - log10(minFreq))
            return plotRect.minX + CGFloat(t) * plotRect.width
        }

        func yPos(for normalizedDB: Double) -> CGFloat {
            let clamped = max(scale.minDB, min(scale.maxDB, normalizedDB))
            let t = (clamped - scale.minDB) / max(1e-6, scale.maxDB - scale.minDB)
            return plotRect.maxY - CGFloat(t) * plotRect.height
        }

        // Subtle 0 dB reference baseline & 300 Hz visual transition divider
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

        let sampleCount = 128
        var pointsA: [CGPoint] = []
        var pointsB: [CGPoint] = []
        var freqs: [Double] = []
        pointsA.reserveCapacity(sampleCount)
        pointsB.reserveCapacity(sampleCount)
        freqs.reserveCapacity(sampleCount)

        for i in 0..<sampleCount {
            let ratio = Double(i) / Double(sampleCount - 1)
            let freq = minFreq * pow(maxFreq / minFreq, ratio)
            let rawA = beforeCurve.magnitudeDB(at: freq) ?? scale.referenceDB
            let rawB = FrequencyCurvePlotScale.sanitizeAfterDB(
                afterCurve.magnitudeDB(at: freq) ?? rawA,
                beforeDB: rawA,
                frequencyHz: freq
            )
            let dbA = scale.normalizedDB(rawA)
            let dbB = scale.normalizedDB(rawB)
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
    public let displayMetrics: TierCurveDisplayMetrics

    public init(
        report: ClosedLoopVerificationReport,
        activePreset: FilterPreset?,
        displayMetrics: TierCurveDisplayMetrics? = nil,
        verifiedIntensity: CalibrationIntensity = .standard,
        sampleRate: Double = 48_000.0
    ) {
        self.report = report
        self.activePreset = activePreset
        self.displayMetrics = displayMetrics ?? TierCurveDisplayMetrics.evaluate(
            report: report,
            activePreset: activePreset,
            verifiedIntensity: verifiedIntensity,
            sampleRate: sampleRate
        )
    }

    public var body: some View {
        let scale = FrequencyCurvePlotScale.compute(
            beforeCurve: report.H_A_avg,
            afterCurve: displayMetrics.afterCurve,
            minimumHalfSpanDB: 12.0
        )
        let spanLabel = String(format: "%.0f / %+.0f dB", scale.minDB, scale.maxDB)
        let badgeLabel: String = {
            if displayMetrics.isMeasuredForCurrentTier {
                return "闭环复测 \(report.convergedRounds) 轮 · 校准后实测"
            }
            if let tierName = activePreset?.intensity.displayName {
                return "当前档位曲线（\(tierName)）"
            }
            return "当前档位曲线"
        }()

        VStack(alignment: .leading, spacing: 12) {
            // Full log-axis + relative dB grid chart
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("完整对数频响（20 Hz – 20 kHz / 相对中频 \(spanLabel)）")
                        .font(DesignTokens.fontCaptionMedium)
                        .foregroundStyle(DesignTokens.textSecondary)
                    Spacer()
                    Text(badgeLabel)
                        .font(DesignTokens.fontCaption)
                        .monospacedDigit()
                        .foregroundStyle(DesignTokens.accentCalibrated)
                }

                Canvas { context, size in
                    drawProGridAndCurves(in: &context, size: size, scale: scale)
                }
                .frame(height: 136)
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
                    value: String(format: "%.1f dB @ %.0f Hz", displayMetrics.effectivePeakReductionDB, report.primaryPeakFrequencyHz)
                )
                metricPill(
                    title: "低频标准差",
                    value: String(format: "%.1f → %.1f dB", report.stdDevBeforeDB, displayMetrics.stdDevAfterDB)
                )
                metricPill(
                    title: "中高频偏移",
                    value: String(format: "%.2f dB", displayMetrics.midHighDeltaDB)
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

    private func drawProGridAndCurves(in context: inout GraphicsContext, size: CGSize, scale: FrequencyCurvePlotScale) {
        let leftMargin: CGFloat = 34
        let rect = CGRect(x: leftMargin, y: 8, width: max(1, size.width - leftMargin - 8), height: max(1, size.height - 16))
        let minFreq = 20.0
        let maxFreq = 20_000.0

        func xPos(_ f: Double) -> CGFloat {
            let t = (log10(max(minFreq, min(maxFreq, f))) - log10(minFreq)) / (log10(maxFreq) - log10(minFreq))
            return rect.minX + CGFloat(t) * rect.width
        }

        func yPos(_ normalizedDB: Double) -> CGFloat {
            let t = (max(scale.minDB, min(scale.maxDB, normalizedDB)) - scale.minDB) / max(1e-6, scale.maxDB - scale.minDB)
            return rect.maxY - CGFloat(t) * rect.height
        }

        let ticks = [scale.minDB, scale.minDB * 0.5, 0.0, scale.maxDB * 0.5, scale.maxDB]
        for db in ticks {
            let y = yPos(db)
            var line = Path()
            line.move(to: CGPoint(x: rect.minX, y: y))
            line.addLine(to: CGPoint(x: rect.maxX, y: y))
            context.stroke(line, with: .color(DesignTokens.strokeSubtle), lineWidth: abs(db) < 0.01 ? 1.0 : 0.5)
            let label = Text(String(format: "%+.0f", db))
                .font(.system(size: 9.5).monospacedDigit())
                .foregroundStyle(DesignTokens.textSecondary)
            context.draw(label, at: CGPoint(x: 16, y: y))
        }

        func curvePath(_ curve: FrequencyResponseCurve, sanitizeAgainst before: FrequencyResponseCurve? = nil) -> Path {
            var p = Path()
            let n = 128
            for i in 0..<n {
                let f = minFreq * pow(maxFreq / minFreq, Double(i) / Double(n - 1))
                let raw = curve.magnitudeDB(at: f) ?? scale.referenceDB
                let adjusted: Double
                if let before {
                    let bRef = before.magnitudeDB(at: f) ?? scale.referenceDB
                    adjusted = FrequencyCurvePlotScale.sanitizeAfterDB(raw, beforeDB: bRef, frequencyHz: f)
                } else {
                    adjusted = raw
                }
                let pt = CGPoint(x: xPos(f), y: yPos(scale.normalizedDB(adjusted)))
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
            curvePath(displayMetrics.afterCurve, sanitizeAgainst: report.H_A_avg),
            with: .color(DesignTokens.accentCalibrated),
            lineWidth: 2.0
        )
    }
}
