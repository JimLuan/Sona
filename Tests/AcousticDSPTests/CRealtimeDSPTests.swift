import AcousticDSP
import CRealtimeDSP
import CoreAudio
import Foundation
import Testing

@Suite("CRealtimeDSP Lock-Free Kernel Tests")
struct CRealtimeDSPTests {
    @Test("Triple-buffer publish enforces slot safety and confirms consumedGeneration")
    func tripleBufferPublishAndGenerationTracking() throws {
        let ctx = try #require(a3_dsp_create(48_000.0))
        defer { a3_dsp_destroy(ctx) }
        a3_dsp_set_ab_mode(ctx, 1)
        a3_dsp_set_loudness_align(ctx, 0)

        var bank1 = A3FilterBank()
        bank1.stageCount = 1
        bank1.stages.0 = A3BiquadCoeffs(b0: 0.75, b1: 0, b2: 0, a1: 0, a2: 0)
        bank1.makeupGainLinear = 1.0

        var bank2 = A3FilterBank()
        bank2.stageCount = 1
        bank2.stages.0 = A3BiquadCoeffs(b0: 0.50, b1: 0, b2: 0, a1: 0, a2: 0)
        bank2.makeupGainLinear = 1.0

        #expect(a3_dsp_publish_bank(ctx, &bank1))
        let inBuf = [Float](repeating: 0.4, count: 512)
        var outL = [Float](repeating: 0, count: 512)
        var outR = [Float](repeating: 0, count: 512)

        // First buffer consumes gen 1 and begins 30 ms fade (1440 frames at 48 kHz)
        a3_dsp_process_planar(ctx, inBuf, inBuf, &outL, &outR, 512)
        let t1 = a3_dsp_read_telemetry(ctx)
        #expect(t1.publishedGeneration == 1)
        #expect(t1.consumedGeneration == 1)

        // Publish bank2 while bank1 is still fading: 3rd slot is free -> succeeds
        #expect(a3_dsp_publish_bank(ctx, &bank2))
        // Publishing a 3rd bank before fade completes must return false (all 3 slots pinned, zero tearing)
        #expect(!a3_dsp_publish_bank(ctx, &bank1))

        // Finish bank1 fade + run bank2 fade to completion
        for _ in 0..<8 {
            a3_dsp_process_planar(ctx, inBuf, inBuf, &outL, &outR, 512)
        }
        let t2 = a3_dsp_read_telemetry(ctx)
        #expect(t2.consumedGeneration == 2)
        #expect(abs(outL[511] - 0.20) < 0.005)
        #expect(abs(outR[511] - 0.20) < 0.005)
    }

    @Test("Orthogonal 30 ms abFade and bankFade produce zero clicks during rapid preset switching")
    func rapidPresetAndABSwitchingIsClicklessAndStable() throws {
        let sr = 48_000.0
        let ctx = try #require(a3_dsp_create(sr))
        defer { a3_dsp_destroy(ctx) }
        a3_dsp_set_loudness_align(ctx, 1)

        let gentle = PEQSolver.makeFilterBank(
            from: FilterPreset(
                intensity: .gentle,
                sections: [BiquadSection(frequencyHz: 63, gainDB: -5.5, q: 4.0)],
                makeupGainDB: 0.4
            ),
            sampleRate: sr
        )
        let standard = PEQSolver.makeFilterBank(
            from: FilterPreset(
                intensity: .standard,
                sections: [
                    BiquadSection(frequencyHz: 63, gainDB: -8.5, q: 5.0),
                    BiquadSection(frequencyHz: 125, gainDB: -6.0, q: 4.5),
                ],
                makeupGainDB: 0.9
            ),
            sampleRate: sr
        )
        let strong = PEQSolver.makeFilterBank(
            from: FilterPreset(
                intensity: .strong,
                sections: [
                    BiquadSection(frequencyHz: 63, gainDB: -11.5, q: 6.5),
                    BiquadSection(frequencyHz: 125, gainDB: -8.0, q: 5.5),
                    BiquadSection(frequencyHz: 210, gainDB: -5.0, q: 4.0),
                ],
                makeupGainDB: 1.4
            ),
            sampleRate: sr
        )
        let banks = [gentle, standard, strong]

        // Continuous 63 Hz sine wave (peak 0.5)
        let blockSize = 256
        let totalBlocks = 120 // ~0.64 s
        var sampleIdx = 0
        var prevOut: Float = 0.0
        var maxDelta: Float = 0.0
        var hasPrev = false

        for block in 0..<totalBlocks {
            if block % 5 == 0 {
                var b = banks[(block / 5) % banks.count]
                _ = a3_dsp_publish_bank(ctx, &b)
            }
            if block % 7 == 0 {
                a3_dsp_set_ab_mode(ctx, UInt32((block / 7) % 2))
            }
            var inL = [Float](repeating: 0, count: blockSize)
            var inR = [Float](repeating: 0, count: blockSize)
            for i in 0..<blockSize {
                let v = Float(0.5 * sin(2.0 * .pi * 63.0 * Double(sampleIdx) / sr))
                inL[i] = v
                inR[i] = v
                sampleIdx += 1
            }
            var outL = [Float](repeating: 0, count: blockSize)
            var outR = [Float](repeating: 0, count: blockSize)
            a3_dsp_process_planar(ctx, inL, inR, &outL, &outR, UInt32(blockSize))

            for i in 0..<blockSize {
                #expect(outL[i].isFinite)
                #expect(outR[i].isFinite)
                #expect(abs(outL[i]) <= 1.0)
                if hasPrev {
                    maxDelta = max(maxDelta, abs(outL[i] - prevOut))
                }
                prevOut = outL[i]
                hasPrev = true
            }
        }

        // Smooth 63 Hz wave step is ~0.0041; clickless crossfade must stay well below 0.03
        #expect(maxDelta < 0.03)
    }

    @Test("Injection strictly replaces Tap input and traverses full Biquad DSP chain")
    func injectionReplacesTapAndTraversesBiquad() throws {
        let sr = 48_000.0
        let ctx = try #require(a3_dsp_create(sr))
        defer { a3_dsp_destroy(ctx) }

        // -9 dB notch at 80 Hz
        let preset = FilterPreset(
            intensity: .standard,
            sections: [BiquadSection(frequencyHz: 80.0, gainDB: -9.0, q: 4.0)],
            makeupGainDB: 0.0
        )
        var bank = PEQSolver.makeFilterBank(from: preset, sampleRate: sr, isClosedLoopVerification: true)
        #expect(a3_dsp_publish_bank(ctx, &bank))
        a3_dsp_set_ab_mode(ctx, 1)
        a3_dsp_set_loudness_align(ctx, 0)

        let frames = 4800 // 100 ms
        let injectedSine: [Float] = (0..<frames).map { i in
            Float(0.5 * sin(2.0 * .pi * 80.0 * Double(i) / sr))
        }
        // Loud distracting Tap signal that must be muted while injection is active
        let tapNoise = [Float](repeating: 0.9, count: frames)
        var outL = [Float](repeating: 0, count: frames)
        var outR = [Float](repeating: 0, count: frames)

        injectedSine.withUnsafeBufferPointer { buf in
            a3_dsp_start_injection(ctx, buf.baseAddress!, UInt64(frames), 1, 0)
            a3_dsp_process_planar(ctx, tapNoise, tapNoise, &outL, &outR, UInt32(frames))
        }

        // Measure RMS of steady-state tail (last 40 ms) vs input RMS (0.5 / sqrt(2))
        let tail = Array(outL.suffix(1920))
        let outRMS = sqrt(tail.reduce(0.0) { $0 + Double($1 * $1) } / Double(tail.count))
        let inRMS = 0.5 / sqrt(2.0)
        let attenDB = 20.0 * log10(max(outRMS, 1e-9) / inRMS)

        #expect(attenDB < -7.5 && attenDB > -10.5)
        let tel = a3_dsp_read_telemetry(ctx)
        #expect(tel.injectCompleted == 1)
        #expect(tel.injectActive == 0)
    }

    @Test("Multi-channel (>2ch) processes only L/R and passes through or zeros remaining channels")
    func multiChannelInterleavedProcessesOnlyFirstTwoChannels() throws {
        let ctx = try #require(a3_dsp_create(48_000.0))
        defer { a3_dsp_destroy(ctx) }

        var bank = A3FilterBank()
        bank.stageCount = 1
        bank.stages.0 = A3BiquadCoeffs(b0: 0.5, b1: 0, b2: 0, a1: 0, a2: 0)
        bank.makeupGainLinear = 1.0
        #expect(a3_dsp_publish_bank(ctx, &bank))
        a3_dsp_set_ab_mode(ctx, 1)
        a3_dsp_set_loudness_align(ctx, 0)

        let frames = 2048
        let ch = 4
        var inBuf = [Float](repeating: 0, count: frames * ch)
        for i in 0..<frames {
            inBuf[i * ch + 0] = 0.6 // L -> should attenuate to 0.3
            inBuf[i * ch + 1] = -0.6 // R -> should attenuate to -0.3
            inBuf[i * ch + 2] = 0.25 // ch2 -> passthrough untouched
            inBuf[i * ch + 3] = -0.35 // ch3 -> passthrough untouched
        }
        var outBuf = [Float](repeating: 0, count: frames * ch)
        a3_dsp_process_interleaved(ctx, inBuf, &outBuf, UInt32(frames), UInt32(ch), UInt32(ch))

        let last = (frames - 1) * ch
        #expect(abs(outBuf[last + 0] - 0.30) < 0.01)
        #expect(abs(outBuf[last + 1] + 0.30) < 0.01)
        #expect(abs(outBuf[last + 2] - 0.25) < 1e-6)
        #expect(abs(outBuf[last + 3] + 0.35) < 1e-6)

        // When injection is active, channels >= 2 must be zeroed
        let injStereo: [Float] = [0.2, 0.2, 0.2, 0.2]
        var outInj = [Float](repeating: 9.0, count: 2 * ch)
        injStereo.withUnsafeBufferPointer { ptr in
            a3_dsp_start_injection(ctx, ptr.baseAddress!, 2, 2, 1)
            a3_dsp_process_interleaved(ctx, inBuf, &outInj, 2, UInt32(ch), UInt32(ch))
        }
        #expect(outInj[2] == 0.0)
        #expect(outInj[3] == 0.0)
        a3_dsp_stop_injection(ctx)
    }

    @Test("Zero-frame telemetry counts consecutive silent buffers and resets on signal")
    func zeroFrameTelemetryCounting() throws {
        let ctx = try #require(a3_dsp_create(48_000.0))
        defer { a3_dsp_destroy(ctx) }

        let silence = [Float](repeating: 0.0, count: 256)
        let active = [Float](repeating: 0.2, count: 256)
        var outL = [Float](repeating: 0.0, count: 256)
        var outR = [Float](repeating: 0.0, count: 256)

        for _ in 0..<5 {
            a3_dsp_process_planar(ctx, silence, silence, &outL, &outR, 256)
        }
        let tSilent = a3_dsp_read_telemetry(ctx)
        #expect(tSilent.totalBuffers == 5)
        #expect(tSilent.nonZeroBuffers == 0)
        #expect(tSilent.consecutiveZeroBuffers == 5)

        a3_dsp_process_planar(ctx, active, active, &outL, &outR, 256)
        let tActive = a3_dsp_read_telemetry(ctx)
        #expect(tActive.totalBuffers == 6)
        #expect(tActive.nonZeroBuffers == 1)
        #expect(tActive.consecutiveZeroBuffers == 0)
        #expect(tActive.inputPeak > 0.19)
    }

    @Test("Unstable or NaN biquad coefficients are sanitized and soft limiter caps output")
    func unstableCoefficientsAndSoftLimiterSafety() throws {
        let ctx = try #require(a3_dsp_create(48_000.0))
        defer { a3_dsp_destroy(ctx) }
        a3_dsp_set_ab_mode(ctx, 1)
        a3_dsp_set_loudness_align(ctx, 1)

        var badBank = A3FilterBank()
        badBank.stageCount = 2
        // Unstable pole (a2 = 1.5) and NaN b0 -> must be sanitized to unity passthrough
        badBank.stages.0 = A3BiquadCoeffs(b0: 1.0, b1: 0.0, b2: 0.0, a1: 2.5, a2: 1.5)
        badBank.stages.1 = A3BiquadCoeffs(b0: .nan, b1: 0.0, b2: 0.0, a1: 0.0, a2: 0.0)
        badBank.makeupGainLinear = 2.0 // Overdrive input to exercise soft limiter

        #expect(a3_dsp_publish_bank(ctx, &badBank))
        let inHot = [Float](repeating: 0.9, count: 2048)
        var outL = [Float](repeating: 0.0, count: 2048)
        var outR = [Float](repeating: 0.0, count: 2048)
        a3_dsp_process_planar(ctx, inHot, inHot, &outL, &outR, 2048)

        for v in outL {
            #expect(v.isFinite)
            #expect(abs(v) <= 1.0)
        }
        #expect(outL[2047] > 0.96 && outL[2047] <= 1.0)
    }

    @Test("Injection start/stop ramps prevent step pops and quality telemetry latches peak, clip, slew, and non-finite")
    func injectionRampAntiPopAndQualityTelemetry() throws {
        let sr = 48_000.0
        let ctx = try #require(a3_dsp_create(sr))
        defer { a3_dsp_destroy(ctx) }

        // Warm up startup ramp with silence
        let warmup = [Float](repeating: 0, count: 2048)
        var outL = [Float](repeating: 0, count: 2048)
        var outR = [Float](repeating: 0, count: 2048)
        a3_dsp_process_planar(ctx, warmup, warmup, &outL, &outR, 2048)
        a3_dsp_reset_telemetry(ctx)

        // Start a loud 65 Hz bass track with +3 dB makeup gain in B-mode, then stop mid-waveform
        let preset = FilterPreset(
            intensity: .standard,
            sections: [BiquadSection(frequencyHz: 65.0, gainDB: -6.0, q: 3.0)],
            makeupGainDB: 3.0
        )
        var bank = PEQSolver.makeFilterBank(from: preset, sampleRate: sr, isClosedLoopVerification: false)
        #expect(a3_dsp_publish_bank(ctx, &bank))
        a3_dsp_set_ab_mode(ctx, 1)
        a3_dsp_set_loudness_align(ctx, 1)

        let refTrack = ReferenceTrackSynthesizer.synthesizeAuditionLoop(sampleRate: sr, durationSeconds: 2.0, channels: 2)
        let block = 512
        var bOutL = [Float](repeating: 0, count: block)
        var bOutR = [Float](repeating: 0, count: block)
        let silent = [Float](repeating: 0, count: block)

        refTrack.withUnsafeBufferPointer { buf in
            a3_dsp_start_injection(ctx, buf.baseAddress!, UInt64(refTrack.count / 2), 2, 1)
            for _ in 0..<40 {
                a3_dsp_process_planar(ctx, silent, silent, &bOutL, &bOutR, UInt32(block))
            }
            // Abruptly stop injection mid-stream; 20 ms ramp must smoothly decay without pop
            a3_dsp_stop_injection(ctx)
            for _ in 0..<10 {
                a3_dsp_process_planar(ctx, silent, silent, &bOutL, &bOutR, UInt32(block))
            }
        }

        let telClean = a3_dsp_read_telemetry(ctx)
        #expect(telClean.maxOutputPeak > 0.1)
        #expect(telClean.maxOutputPeak <= 0.85)
        #expect(telClean.clippedSampleCount == 0)
        #expect(telClean.nonFiniteCount == 0)
        #expect(telClean.maxSlewRate <= 0.10)
        #expect(telClean.injectActive == 0)

        // Verify clipping counter & maxOutputPeak latch on deliberate overdrive, then clear on reset
        a3_dsp_reset_telemetry(ctx)
        var hotBank = A3FilterBank()
        hotBank.stageCount = 0
        hotBank.makeupGainLinear = 3.0
        #expect(a3_dsp_publish_bank(ctx, &hotBank))
        let hotIn = [Float](repeating: 0.9, count: 2048)
        a3_dsp_process_planar(ctx, hotIn, hotIn, &outL, &outR, 2048)
        let telClip = a3_dsp_read_telemetry(ctx)
        #expect(telClip.maxOutputPeak >= 0.98)
        #expect(telClip.clippedSampleCount > 0)

        a3_dsp_reset_telemetry(ctx)
        let telReset = a3_dsp_read_telemetry(ctx)
        #expect(telReset.maxOutputPeak == 0)
        #expect(telReset.clippedSampleCount == 0)
        #expect(telReset.maxSlewRate == 0)
        #expect(telReset.nonFiniteCount == 0)
    }

    @Test("192 kHz resetStates + gentle/standard/strong tier switching stays bounded without clipping or oscillation")
    func highSampleRateRestartAndTierSwitchingStability() {
        let sampleRate = 192_000.0
        guard let ctx = a3_dsp_create(sampleRate) else {
            Issue.record("Failed to create DSP context at 192 kHz")
            return
        }
        defer { a3_dsp_destroy(ctx) }

        // Build a realistic room curve with strong bass modal peaks (typical desktop speaker @ 126 Hz & 180 Hz)
        let freqs = (0..<96).map { i in 20.0 * pow(1000.0, Double(i) / 95.0) }
        let mags = freqs.map { f -> Double in
            let p1 = 9.5 * exp(-pow((f - 126.0) / 14.0, 2.0))
            let p2 = 6.0 * exp(-pow((f - 185.0) / 20.0, 2.0))
            return p1 + p2
        }
        let curve = FrequencyResponseCurve(frequenciesHz: freqs, magnitudesDB: mags)

        let intensities: [CalibrationIntensity] = [.gentle, .standard, .strong]
        let presets: [CalibrationIntensity: FilterPreset] = Dictionary(uniqueKeysWithValues: intensities.map { tier in
            let raw = PEQSolver.solve(response: curve, intensity: tier, sampleRate: sampleRate).preset
            return (tier, LoudnessMatcher.auditionPreset(from: raw, sampleRate: sampleRate))
        })

        let refTrack = ReferenceTrackSynthesizer.synthesizeAuditionLoop(
            sampleRate: sampleRate,
            durationSeconds: 1.5,
            channels: 2
        )

        func makeBank(_ preset: FilterPreset) -> A3FilterBank {
            var bank = A3FilterBank()
            bank.stageCount = UInt32(min(preset.sections.count, Int(A3_DSP_MAX_STAGES)))
            bank.makeupGainLinear = pow(10.0, preset.makeupGainDB / 20.0)
            withUnsafeMutablePointer(to: &bank.stages) { ptr in
                ptr.withMemoryRebound(to: A3BiquadCoeffs.self, capacity: Int(A3_DSP_MAX_STAGES)) { buf in
                    for i in 0..<Int(bank.stageCount) {
                        let c = PEQSolver.biquadCoefficients(for: preset.sections[i], sampleRate: sampleRate)
                        buf[i] = A3BiquadCoeffs(b0: c.b0, b1: c.b1, b2: c.b2, a1: c.a1, a2: c.a2)
                    }
                }
            }
            return bank
        }

        let blockFrames = 512
        let zeros = [Float](repeating: 0, count: blockFrames)
        var outL = [Float](repeating: 0, count: blockFrames)
        var outR = [Float](repeating: 0, count: blockFrames)

        // Simulate 3 consecutive stop -> resetStates -> start cycles with idle + B-mode playback + tier switching
        for cycle in 0..<3 {
            a3_dsp_reset_states(ctx)
            var gentleBank = makeBank(presets[.gentle]!)
            #expect(a3_dsp_publish_bank(ctx, &gentleBank))
            a3_dsp_set_ab_mode(ctx, 1)
            a3_dsp_set_loudness_align(ctx, 1)
            a3_dsp_reset_telemetry(ctx)

            // Idle phase (~250 ms at 192 kHz = ~94 blocks)
            for _ in 0..<94 {
                a3_dsp_process_planar(ctx, zeros, zeros, &outL, &outR, UInt32(blockFrames))
            }
            let idleTel = a3_dsp_read_telemetry(ctx)
            #expect(idleTel.maxOutputPeak <= 1e-5, "Cycle \(cycle) idle output leaked: \(idleTel.maxOutputPeak)")
            #expect(idleTel.clippedSampleCount == 0)
            #expect(idleTel.nonFiniteCount == 0)

            // Playback + tier switches across gentle -> standard -> strong -> gentle
            a3_dsp_reset_telemetry(ctx)
            refTrack.withUnsafeBufferPointer { buf in
                a3_dsp_start_injection(ctx, buf.baseAddress!, UInt64(refTrack.count / 2), 2, 1)
            }

            let tierOrder: [CalibrationIntensity] = [.gentle, .standard, .strong, .gentle]
            for tier in tierOrder {
                var bank = makeBank(presets[tier]!)
                #expect(a3_dsp_publish_bank(ctx, &bank))
                for _ in 0..<45 {
                    a3_dsp_process_planar(ctx, zeros, zeros, &outL, &outR, UInt32(blockFrames))
                }
            }
            a3_dsp_stop_injection(ctx)
            for _ in 0..<25 {
                a3_dsp_process_planar(ctx, zeros, zeros, &outL, &outR, UInt32(blockFrames))
            }

            let playTel = a3_dsp_read_telemetry(ctx)
            #expect(playTel.maxOutputPeak > 0.05)
            #expect(playTel.maxOutputPeak <= 0.85, "Cycle \(cycle) peak exceeded 0.85: \(playTel.maxOutputPeak)")
            #expect(playTel.clippedSampleCount == 0, "Cycle \(cycle) clipped samples: \(playTel.clippedSampleCount)")
            #expect(playTel.nonFiniteCount == 0, "Cycle \(cycle) nonFinite: \(playTel.nonFiniteCount)")
            #expect(playTel.maxSlewRate <= 0.25, "Cycle \(cycle) maxSlew exceeded 0.25: \(playTel.maxSlewRate)")
        }
    }
}
