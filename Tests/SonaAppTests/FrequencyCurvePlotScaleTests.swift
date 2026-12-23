import AcousticDSP
import Foundation
import Testing
@testable import SonaApp

@Suite("FrequencyCurvePlotScale & Deep-Null Projection Guard Tests")
struct FrequencyCurvePlotScaleTests {
    @Test("Relative 0 dB normalization centers -26 dBFS room curves and expands Y-axis for real peaks")
    func relativeNormalizationCentersNegativeDBFSCurves() {
        let freqs = Deconvolver.canonicalFrequencyGrid(count: 128, minHz: 20.0, maxHz: 20_000.0)
        let magsA = freqs.map { f -> Double in
            if abs(f - 110.0) < 15.0 { return -8.5 } // +18 dB peak above -26.5 dBFS midband
            if f < 40.0 { return -58.0 }             // natural sub-bass roll-off
            return -26.5 + 1.5 * sin(log10(f) * 3.0)
        }
        let magsB = freqs.map { f -> Double in
            if abs(f - 110.0) < 15.0 { return -20.0 }
            if f > 13_500.0 && f < 14_500.0 { return 82.0 } // legacy deep-null spike
            if f < 40.0 { return -58.0 }
            return -26.5 + 1.5 * sin(log10(f) * 3.0)
        }

        let curveA = FrequencyResponseCurve(frequenciesHz: freqs, magnitudesDB: magsA, sampleRate: 48_000)
        let curveB = FrequencyResponseCurve(frequenciesHz: freqs, magnitudesDB: magsB, sampleRate: 48_000)

        let scale = FrequencyCurvePlotScale.compute(beforeCurve: curveA, afterCurve: curveB)
        #expect(abs(scale.referenceDB - (-26.5)) < 2.0)
        #expect(scale.minDB <= -12.0)
        #expect(scale.maxDB >= 18.0)

        // Midband normalizes near 0 dB instead of being pinned to the floor
        let norm1k = scale.normalizedDB(curveA.magnitudeDB(at: 1000.0) ?? -26.5)
        #expect(abs(norm1k) < 3.0)

        // Legacy +82 dB high-frequency spike is sanitized back to beforeCurve
        let raw14kA = curveA.magnitudeDB(at: 14_000.0) ?? -26.5
        let raw14kB = curveB.magnitudeDB(at: 14_000.0) ?? 82.0
        let sanitized14k = FrequencyCurvePlotScale.sanitizeAfterDB(raw14kB, beforeDB: raw14kA, frequencyHz: 14_000.0)
        #expect(abs(sanitized14k - raw14kA) < 1e-6)
    }

    @Test("ClosedLoopRefiner.projectToSpatialAverage suppresses deep-null +118 dB subtraction spikes")
    func projectToSpatialAverageSuppressesDeepNullSpikes() {
        let freqs = Deconvolver.canonicalFrequencyGrid(count: 128, minHz: 20.0, maxHz: 20_000.0)
        let haAvg = FrequencyResponseCurve(
            frequenciesHz: freqs,
            magnitudesDB: freqs.map { $0 > 13_000.0 ? -36.0 : -26.0 },
            sampleRate: 48_000
        )
        let haCenter = FrequencyResponseCurve(
            frequenciesHz: freqs,
            magnitudesDB: freqs.map { ($0 >= 13_500.0 && $0 <= 14_800.0) ? -144.3 : -24.0 },
            sampleRate: 48_000
        )
        let hbCenter = FrequencyResponseCurve(
            frequenciesHz: freqs,
            magnitudesDB: freqs.map { f in
                if abs(f - 100.0) < 12.0 { return -32.0 } // real -8 dB bass cut
                return -24.5
            },
            sampleRate: 48_000
        )

        let projected = ClosedLoopRefiner.projectToSpatialAverage(
            H_A_avg: haAvg,
            H_A_center: haCenter,
            H_B_center: hbCenter
        )

        // Real -8 dB low-frequency cut is preserved
        let cutAt100 = (projected.magnitudeDB(at: 100.0) ?? 0.0) - (haAvg.magnitudeDB(at: 100.0) ?? 0.0)
        #expect(cutAt100 < -6.0 && cutAt100 > -10.0)

        // Deep-null spike at 14 kHz is suppressed (no +82 dB spike!)
        let at14k = projected.magnitudeDB(at: 14_000.0) ?? 999.0
        #expect(abs(at14k - (-36.0)) < 1.0)
    }
}
