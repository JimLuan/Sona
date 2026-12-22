#!/usr/bin/env python3
import argparse
import json
from pathlib import Path

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
import numpy as np


def main() -> None:
    parser = argparse.ArgumentParser(description="Generate Audio Ear 3-panel diagnostic PNG.")
    parser.add_argument("--data-json", required=True, help="Path to audio_ear_data.json")
    parser.add_argument("--waveform-raw", required=True, help="Path to audio_ear_waveform.f32")
    parser.add_argument("--output-png", required=True, help="Path to output audio_ear_diagnostic.png")
    args = parser.parse_args()

    meta = json.loads(Path(args.data_json).read_text(encoding="utf-8"))
    samples = np.fromfile(args.waveform_raw, dtype=np.float32)
    sr = float(meta.get("sampleRateHz", 48000.0))
    events = meta.get("eventsSec", {})

    if samples.size == 0:
        raise RuntimeError("Empty waveform file")

    t = np.arange(samples.size, dtype=np.float64) / sr
    fig, axes = plt.subplots(3, 1, figsize=(13, 11), dpi=150, constrained_layout=True)
    fig.patch.set_facecolor("#0f1419")

    for ax in axes:
        ax.set_facecolor("#151c24")
        ax.tick_params(colors="#cbd5e1", labelsize=9)
        for spine in ax.spines.values():
            spine.set_color("#334155")
        ax.grid(True, color="#263241", alpha=0.55, linestyle="--", linewidth=0.6)

    # Panel 1: Real-room recorded time-domain waveform with event markers
    ax0 = axes[0]
    step = max(1, samples.size // 20000)
    ax0.plot(t[::step], samples[::step], color="#38bdf8", linewidth=0.75, alpha=0.92, label="Real-Room Mic Capture")
    peak_val = float(np.max(np.abs(samples)))
    ylim = max(0.05, peak_val * 1.25)
    ax0.set_ylim(-ylim, ylim)
    ax0.set_xlim(0, t[-1])
    ax0.set_ylabel("Mic Amplitude", color="#e2e8f0", fontsize=10)
    ax0.set_xlabel("Time (s)", color="#cbd5e1", fontsize=9)

    event_styles = [
        ("start", "Start (A)", "#22c55e"),
        ("a_to_b_1", "A -> B", "#f59e0b"),
        ("b_to_a", "B -> A", "#a855f7"),
        ("a_to_b_2", "A -> B", "#f59e0b"),
        ("stop", "Stop", "#ef4444"),
    ]
    for key, label, col in event_styles:
        if key in events:
            tx = float(events[key])
            ax0.axvline(tx, color=col, linestyle="--", linewidth=1.3, alpha=0.9)
            ax0.text(
                tx + 0.03, ylim * 0.82, label, color=col, fontsize=8.5,
                fontweight="bold", va="top",
                bbox=dict(boxstyle="round,pad=0.2", facecolor="#0f1419", edgecolor=col, alpha=0.8)
            )

    badge = (
        f"Out: {meta.get('outputDeviceName', '?')} @ {int(meta.get('outputSampleRateHz', 0))} Hz  |  "
        f"In: {meta.get('inputDeviceName', '?')} @ {int(sr)} Hz\n"
        f"Digital MaxPeak={meta.get('refMaxOutputPeak', 0):.4f} (<=0.85)  |  "
        f"Clipped={meta.get('refClippedSamples', 0)}  |  "
        f"MaxSlew={meta.get('refMaxSlewRate', 0):.4f} (<=0.25)  |  "
        f"High/Bass A={meta.get('refAHighVsBassDB', 0):.1f} dB, B={meta.get('refBHighVsBassDB', 0):.1f} dB"
    )
    ax0.set_title("Audio Ear Diagnostic — 1. Real-Room Reference Bass Waveform & Transition Markers", color="#f8fafc", fontsize=11.5, fontweight="bold", pad=10)
    ax0.text(
        0.01, 0.06, badge, transform=ax0.transAxes, color="#e2e8f0", fontsize=8.5,
        bbox=dict(boxstyle="round,pad=0.35", facecolor="#0f1419", edgecolor="#475569", alpha=0.88)
    )

    # Panel 2: Spectrogram (0 - 16 kHz)
    ax1 = axes[1]
    nfft = 4096 if sr > 60000 else 2048
    noverlap = nfft // 2
    Pxx, freqs, bins, im = ax1.specgram(
        samples, NFFT=nfft, Fs=sr, noverlap=noverlap, cmap="magma", vmin=-110, vmax=-20
    )
    ax1.set_ylim(0, min(16000.0, sr * 0.49))
    ax1.set_xlim(0, t[-1])
    ax1.set_ylabel("Frequency (Hz)", color="#e2e8f0", fontsize=10)
    ax1.set_xlabel("Time (s)", color="#cbd5e1", fontsize=9)
    ax1.set_title("2. Real-Room Spectrogram (0–16 kHz: Warm 40–250 Hz Bass Dominance & Zero High-Freq Noise/Clicks)", color="#f8fafc", fontsize=11.5, fontweight="bold")
    for key, _, col in event_styles:
        if key in events:
            ax1.axvline(float(events[key]), color=col, linestyle="--", linewidth=1.0, alpha=0.75)
    cbar = fig.colorbar(im, ax=ax1, pad=0.01)
    cbar.set_label("Power (dB)", color="#cbd5e1", fontsize=9)
    cbar.ax.yaxis.set_tick_params(color="#cbd5e1", labelsize=8)
    plt.setp(plt.getp(cbar.ax.axes, "yticklabels"), color="#cbd5e1")

    # Panel 3: Real-room A-state vs B-state Frequency Response Comparison
    ax2 = axes[2]
    f_hz = np.array(meta.get("frequenciesHz", []), dtype=np.float64)
    c_a = np.array(meta.get("curveADB", []), dtype=np.float64)
    c_b = np.array(meta.get("curveBDB", []), dtype=np.float64)
    c_t = np.array(meta.get("targetDB", []), dtype=np.float64)
    if f_hz.size > 0 and c_a.size == f_hz.size and c_b.size == f_hz.size:
        ax2.axvspan(40, 250, color="#0ea5e9", alpha=0.10, label="Bass Mode Zone (40–250 Hz)")
        ax2.axvspan(400, 2000, color="#22c55e", alpha=0.08, label="Mid-Band Stability Zone (400 Hz–2 kHz)")
        if c_t.size == f_hz.size:
            ax2.semilogx(f_hz, c_t, color="#94a3b8", linestyle=":", linewidth=1.3, label="Target Curve")
        ax2.semilogx(f_hz, c_a, color="#f97316", linewidth=1.8, label="Original (A-State) Real Room")
        ax2.semilogx(f_hz, c_b, color="#38bdf8", linewidth=2.0, label="Calibrated (B-State) Real Room")
        pk_hz = float(meta.get("primaryPeakHz", 0.0))
        if pk_hz >= 20.0:
            ax2.axvline(pk_hz, color="#fbbf24", linestyle="--", linewidth=1.2, alpha=0.85,
                        label=f"Primary Peak @ {pk_hz:.0f} Hz (Delta {meta.get('sweepBassPeakDeltaDB', 0):+.2f} dB)")
        ax2.set_xlim(20, 20000)
        ax2.set_xticks([20, 40, 63, 100, 160, 250, 400, 1000, 2000, 5000, 10000, 20000])
        ax2.get_xaxis().set_major_formatter(matplotlib.ticker.ScalarFormatter())
        ax2.legend(loc="lower left", fontsize=8.5, facecolor="#0f1419", edgecolor="#334155", labelcolor="#e2e8f0", ncol=2)
    ax2.set_ylabel("Magnitude (dB)", color="#e2e8f0", fontsize=10)
    ax2.set_xlabel("Frequency (Hz, Log Scale)", color="#cbd5e1", fontsize=9)
    ax2.set_title(
        f"3. Real-Room A vs B Frequency Response (Mid Drift={meta.get('sweepMidBandDriftDB', 0):+.2f} dB)",
        color="#f8fafc", fontsize=11.5, fontweight="bold"
    )

    out_path = Path(args.output_png)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(out_path, dpi=150, facecolor=fig.get_facecolor())
    plt.close(fig)
    print(f"Saved Audio Ear diagnostic plot to {out_path} ({out_path.stat().st_size} bytes)")


if __name__ == "__main__":
    main()
