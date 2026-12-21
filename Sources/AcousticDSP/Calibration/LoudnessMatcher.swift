import Foundation

/// Computes pink-noise weighted broadband loudness compensation and enforces
/// strict zero-makeup-gain during B-state closed-loop verification (frozen-spec-addendum P0-2).
public enum LoudnessMatcher {
    public static let maxMakeupGainDB: Double = 3.0
    public static let minMakeupGainDB: Double = 0.0

    /// Computes broadband pink-noise loudness loss caused by cut-only PEQ sections
    /// and returns a bounded positive makeup gain in [0.0, +3.0] dB.
    public static func computeMakeupGainDB(
        sections: [BiquadSection],
        sampleRate: Double = 48_000.0
    ) -> Double {
        guard !sections.isEmpty else { return 0.0 }
        let grid = Deconvolver.canonicalFrequencyGrid(count: 256, minHz: 20.0, maxHz: 20_000.0)
        // Pink noise PSD (~ 1/f) has equal energy per logarithmic frequency bin.
        var origPower = 0.0
        var eqPower = 0.0
        for f in grid {
            let eqDB = PEQSolver.combinedMagnitudeDB(of: sections, at: f, sampleRate: sampleRate)
            origPower += 1.0
            eqPower += pow(10.0, eqDB / 10.0)
        }
        guard origPower > 0, eqPower > 1e-12 else { return 0.0 }
        let deltaPinkDB = 10.0 * log10(eqPower / origPower)
        let neededGain = -deltaPinkDB
        return min(maxMakeupGainDB, max(minMakeupGainDB, neededGain))
    }

    /// Returns the linear makeup gain to apply to the realtime DSP bank.
    /// During closed-loop B-state verification, makeup gain is strictly locked to 1.0 (0 dB).
    public static func effectiveMakeupGainLinear(
        preset: FilterPreset,
        isClosedLoopVerification: Bool,
        loudnessAlignEnabled: Bool
    ) -> Double {
        if isClosedLoopVerification || !loudnessAlignEnabled {
            return 1.0
        }
        let clampedDB = min(maxMakeupGainDB, max(minMakeupGainDB, preset.makeupGainDB))
        return pow(10.0, clampedDB / 20.0)
    }

    /// Returns a copy of the preset with makeup gain stripped to 0.0 dB for closed-loop B-state testing.
    public static func verificationPreset(from preset: FilterPreset) -> FilterPreset {
        FilterPreset(
            intensity: preset.intensity,
            sections: preset.sections,
            makeupGainDB: 0.0
        )
    }

    /// Returns a copy of the preset with freshly computed pink-noise makeup gain for audition delivery.
    public static func auditionPreset(
        from preset: FilterPreset,
        sampleRate: Double = 48_000.0
    ) -> FilterPreset {
        let makeupDB = computeMakeupGainDB(sections: preset.sections, sampleRate: sampleRate)
        return FilterPreset(
            intensity: preset.intensity,
            sections: preset.sections,
            makeupGainDB: makeupDB
        )
    }
}
