import Foundation

/// Synthesizes a warm, clean, zero-harshness low-frequency Bass audition loop (45–125 Hz room-mode
/// groove + soft deep kick + gentle mid-range harmonic pad) for A/B listening comparison.
///
/// Key engineering invariants:
/// - Zero white-noise / hi-hat components (completely eliminates sample-rate-dependent harsh static at 192 kHz).
/// - Continuous phase accumulation across bass note changes (zero phase-jump clicks at bar boundaries).
/// - Safe loudness & headroom: targetRMSDBFS = -18.0 dBFS, hard peak cap = -6.0 dBFS (~0.501 linear)
///   so even with +3.0 dB B-state makeupGainLinear, digital output peaks stay well below 0.85 with zero clipping.
public enum ReferenceTrackSynthesizer {
    /// Generates an interleaved Float32 stereo (or mono) low-frequency audition loop.
    public static func synthesizeAuditionLoop(
        sampleRate: Double = 48_000.0,
        durationSeconds: Double = 8.0,
        channels: Int = 2,
        targetRMSDBFS: Double = -18.0
    ) -> [Float] {
        let sr = (sampleRate > 0 && sampleRate.isFinite) ? sampleRate : 48_000.0
        let frames = max(1, Int((durationSeconds * sr).rounded()))
        let outCh = channels == 2 ? 2 : 1

        var left = [Double](repeating: 0.0, count: frames)
        var right = [Double](repeating: 0.0, count: frames)

        let beatSec = 0.50 // 120 BPM (exact 4 bars per 8.0 s)
        let barSec = beatSec * 4.0
        // Room-mode bass progression targeting 45 / 65 / 90 / 125 Hz standing wave band
        let bassNotesHz: [Double] = [45.0, 65.0, 90.0, 125.0]
        // Warm, pure mid-range harmonic triad (440 / 554.37 / 659.25 / 880 Hz) for 400 Hz-2 kHz timbre stability
        let padChordHz: [Double] = [440.0, 554.36526195, 659.25511383, 880.0]

        var bassPhase = 0.0

        for i in 0..<frames {
            let t = Double(i) / sr
            let beatPos = fmod(t, beatSec)
            let beatIndex = Int(floor(t / beatSec)) % 4
            let barIndex = Int(floor(t / barSec)) % bassNotesHz.count
            let barPos = fmod(t, barSec)

            // 1. Soft, deep rounded kick drum on beats 0 & 2 (smooth 10 ms raised-cosine attack, 92 Hz -> 44 Hz)
            var kick = 0.0
            if beatIndex == 0 || beatIndex == 2 {
                let attack = beatPos < 0.010
                    ? 0.5 * (1.0 - cos(.pi * beatPos / 0.010))
                    : 1.0
                let decay = exp(-beatPos / 0.115)
                let env = attack * decay
                let kickPhase = 2.0 * .pi * (44.0 * beatPos + 48.0 * 0.045 * (1.0 - exp(-beatPos / 0.045)))
                kick = 0.42 * env * sin(kickPhase)
            }

            // 2. Warm sustained bass groove with continuous phase accumulation (zero bar-boundary clicks)
            let fBass = bassNotesHz[barIndex]
            bassPhase += 2.0 * .pi * fBass / sr
            if bassPhase > 2.0 * .pi * 1024.0 {
                bassPhase = fmod(bassPhase, 2.0 * .pi)
            }
            let attackGate = barPos < 0.040
                ? 0.5 * (1.0 - cos(.pi * barPos / 0.040))
                : 1.0
            let releaseRem = max(0.0, barSec - barPos)
            let releaseGate = releaseRem < 0.090
                ? 0.5 * (1.0 - cos(.pi * releaseRem / 0.090))
                : 1.0
            let bassGate = attackGate * releaseGate
            let bassPulse = 0.78 + 0.22 * cos(2.0 * .pi * beatPos / beatSec)
            let bass = 0.54 * bassGate * bassPulse * (
                sin(bassPhase)
                + 0.20 * sin(2.0 * bassPhase)
                + 0.04 * sin(3.0 * bassPhase)
            )

            // 3. Gentle warm mid-range harmonic pad (pure sines, zero energy above 1 kHz)
            let padEnv = 0.76 + 0.24 * sin(2.0 * .pi * t / (barSec * 2.0))
            var padL = 0.0
            var padR = 0.0
            for (idx, fPad) in padChordHz.enumerated() {
                let weight = idx == 3 ? 0.55 : 1.0
                let phaseL = 2.0 * .pi * fPad * t
                let phaseR = phaseL + Double(idx + 1) * 0.14
                padL += weight * sin(phaseL)
                padR += weight * sin(phaseR)
            }
            padL *= 0.055 * padEnv
            padR *= 0.055 * padEnv

            left[i] = kick + bass + padL
            right[i] = kick + bass + padR
        }

        // Seamless loop edge crossfade (30 ms raised-cosine) so looping produces zero click
        let fadeLen = min(frames / 8, Int((0.030 * sr).rounded()))
        if fadeLen > 1 {
            for i in 0..<fadeLen {
                let alpha = 0.5 * (1.0 - cos(.pi * Double(i) / Double(fadeLen - 1)))
                left[i] *= alpha
                right[i] *= alpha
                left[frames - 1 - i] *= alpha
                right[frames - 1 - i] *= alpha
            }
        }

        // Normalize to targetRMSDBFS (-18.0 dBFS) with strict -6.0 dBFS (~0.501) peak headroom
        var sumSq = 0.0
        var maxAbs = 0.0
        for i in 0..<frames {
            sumSq += 0.5 * (left[i] * left[i] + right[i] * right[i])
            maxAbs = max(maxAbs, max(abs(left[i]), abs(right[i])))
        }
        let curRMS = sqrt(sumSq / Double(frames))
        let targetRMS = pow(10.0, targetRMSDBFS / 20.0)
        let peakCap = pow(10.0, -6.0 / 20.0)
        var gain = curRMS > 1e-12 ? (targetRMS / curRMS) : 0.0
        if maxAbs * gain > peakCap && maxAbs > 1e-12 {
            gain = peakCap / maxAbs
        }

        if outCh == 1 {
            var mono = [Float](repeating: 0.0, count: frames)
            for i in 0..<frames {
                mono[i] = Float(0.5 * (left[i] + right[i]) * gain)
            }
            return mono
        }

        var interleaved = [Float](repeating: 0.0, count: frames * 2)
        for i in 0..<frames {
            interleaved[i * 2] = Float(left[i] * gain)
            interleaved[i * 2 + 1] = Float(right[i] * gain)
        }
        return interleaved
    }
}
