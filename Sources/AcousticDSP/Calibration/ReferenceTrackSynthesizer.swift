import Accelerate
import Foundation

/// Synthesizes a royalty-free, seamlessly looping low-frequency bass & drum audition track
/// designed to be played through the CRealtimeDSP injector for direct A/B comparison.
public enum ReferenceTrackSynthesizer {
    /// Generates an interleaved stereo or mono Float32 audition loop (~12 seconds at 100 BPM = 5 bars).
    /// Includes tight kick pulses, sustained sub/bass notes at 45/65/90/125 Hz (room-mode region),
    /// warm pink-noise brush texture, and a gentle mid-range harmonic reference (440/660/880 Hz).
    public static func synthesizeAuditionLoop(
        sampleRate: Double = 48_000.0,
        durationSeconds: Double = 12.0,
        channels: Int = 2,
        targetRMSDBFS: Double = -12.0
    ) -> [Float] {
        let sr = max(8_000.0, sampleRate)
        let frames = max(1_024, Int((durationSeconds * sr).rounded()))
        let outCh = channels == 2 ? 2 : 1

        var left = [Double](repeating: 0.0, count: frames)
        var right = [Double](repeating: 0.0, count: frames)

        let bpm = 100.0
        let beatSec = 60.0 / bpm // 0.60 s
        let barSec = beatSec * 4.0 // 2.40 s
        let bassNotesHz: [Double] = [45.0, 65.0, 90.0, 125.0, 65.0]
        let padChordHz: [Double] = [440.0, 659.25, 880.0]

        var rng = SplitMix64(seed: 0xA3A3_BA55_1009_0042)
        var p0 = 0.0, p1 = 0.0, p2 = 0.0

        for i in 0..<frames {
            let t = Double(i) / sr
            let beatPos = fmod(t, beatSec)
            let beatIndex = Int(floor(t / beatSec)) % 4
            let barIndex = Int(floor(t / barSec)) % bassNotesHz.count
            let barPos = fmod(t, barSec)

            // 1. Kick drum on beats 0 & 2 (pitch sweep 115 Hz -> 45 Hz)
            var kick = 0.0
            if beatIndex == 0 || beatIndex == 2 {
                let env = exp(-beatPos / 0.085) * min(1.0, beatPos / 0.003)
                let phase = 2.0 * .pi * (45.0 * beatPos + 70.0 * 0.040 * (1.0 - exp(-beatPos / 0.040)))
                kick = 0.58 * env * sin(phase)
            }

            // 2. Sustained bass groove stepping through 45 / 65 / 90 / 125 Hz room-mode zone
            let fBass = bassNotesHz[barIndex]
            let bassGate = min(1.0, barPos / 0.025) * min(1.0, max(0.0, (barSec - barPos) / 0.060))
            let bassPulse = 0.75 + 0.25 * cos(2.0 * .pi * beatPos / beatSec)
            let bass = 0.48 * bassGate * bassPulse * (
                sin(2.0 * .pi * fBass * t)
                + 0.22 * sin(2.0 * .pi * (fBass * 2.0) * t)
            )

            // 3. Clean mid-range harmonic pad (440/660/880 Hz) to verify 300 Hz+ timbre preservation
            let padEnv = 0.70 + 0.30 * sin(2.0 * .pi * t / (barSec * 2.0))
            var padL = 0.0
            var padR = 0.0
            for (idx, fPad) in padChordHz.enumerated() {
                let phaseL = 2.0 * .pi * fPad * t
                let phaseR = phaseL + Double(idx + 1) * 0.18
                padL += sin(phaseL)
                padR += sin(phaseR)
            }
            padL *= 0.055 * padEnv
            padR *= 0.055 * padEnv

            // 4. Subtle brushed hi-hat / warm pink texture on off-beats
            let w = rng.nextUniformMinusOneToOne()
            p0 = 0.98 * p0 + 0.02 * w
            p1 = 0.90 * p1 + 0.10 * w
            p2 = 0.60 * p2 + 0.40 * w
            let hatTime = fmod(t + beatSec * 0.5, beatSec)
            let hatEnv = exp(-hatTime / 0.032) * min(1.0, hatTime / 0.002)
            let brush = 0.035 * (p0 + p1) + 0.075 * hatEnv * (w - p2)

            left[i] = kick + bass + padL + brush
            right[i] = kick + bass + padR + brush * 0.92
        }

        // Seamless loop edge crossfade (25 ms) so looping produces zero click
        let fadeLen = min(frames / 8, Int((0.025 * sr).rounded()))
        if fadeLen > 1 {
            for i in 0..<fadeLen {
                let alpha = 0.5 * (1.0 - cos(.pi * Double(i) / Double(fadeLen - 1)))
                left[i] *= alpha
                right[i] *= alpha
                left[frames - 1 - i] *= alpha
                right[frames - 1 - i] *= alpha
            }
        }

        // Normalize to targetRMSDBFS with -1.5 dBFS peak headroom
        var sumSq = 0.0
        var maxAbs = 0.0
        for i in 0..<frames {
            sumSq += 0.5 * (left[i] * left[i] + right[i] * right[i])
            maxAbs = max(maxAbs, max(abs(left[i]), abs(right[i])))
        }
        let curRMS = sqrt(sumSq / Double(frames))
        let targetRMS = pow(10.0, targetRMSDBFS / 20.0)
        let peakCap = pow(10.0, -1.5 / 20.0)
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
        } else {
            var interleaved = [Float](repeating: 0.0, count: frames * 2)
            for i in 0..<frames {
                interleaved[i * 2] = Float(left[i] * gain)
                interleaved[i * 2 + 1] = Float(right[i] * gain)
            }
            return interleaved
        }
    }
}
