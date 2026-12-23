import Foundation

/// Single-file mobile companion web page served over LAN HTTPS for iOS Safari / Android Chrome.
/// Zero acoustic jargon, large tap target, raw mono Float32 PCM capture with acoustic preamble sync.
public enum LanWebMicPage {
    public static func renderHTML(token: String) -> String {
        let escapedToken = escapeForJS(token)
        return """
        <!DOCTYPE html>
        <html lang="zh-Hans">
        <head>
          <meta charset="utf-8" />
          <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover" />
          <title>Sona · 手机测音助手</title>
          <style>
            :root {
              color-scheme: dark;
              --bg: #111317;
              --card: #1b1f27;
              --text: #f4f6fa;
              --muted: #9aa3b2;
              --accent: #34c759;
              --accent-active: #28a745;
              --warn: #ffb020;
            }
            * { box-sizing: border-box; -webkit-tap-highlight-color: transparent; }
            body {
              margin: 0;
              min-height: 100dvh;
              background: var(--bg);
              color: var(--text);
              font-family: -apple-system, BlinkMacSystemFont, "PingFang SC", "Helvetica Neue", sans-serif;
              display: flex;
              align-items: center;
              justify-content: center;
              padding: 20px;
            }
            .card {
              width: 100%;
              max-width: 420px;
              background: var(--card);
              border-radius: 24px;
              padding: 28px 22px;
              text-align: center;
              box-shadow: 0 18px 40px rgba(0,0,0,0.45);
            }
            h1 { margin: 0 0 8px; font-size: 22px; font-weight: 700; }
            .sub { margin: 0 0 22px; font-size: 15px; line-height: 1.5; color: var(--muted); }
            .badge {
              display: inline-block;
              padding: 6px 14px;
              border-radius: 999px;
              background: rgba(52, 199, 89, 0.16);
              color: var(--accent);
              font-size: 13px;
              font-weight: 600;
              margin-bottom: 18px;
            }
            .btn {
              width: 100%;
              min-height: 60px;
              border: 0;
              border-radius: 16px;
              background: var(--accent);
              color: #08120a;
              font-size: 18px;
              font-weight: 700;
              cursor: pointer;
              transition: transform 0.12s ease, opacity 0.12s ease;
            }
            .btn:active { transform: scale(0.98); background: var(--accent-active); }
            .btn:disabled { opacity: 0.55; cursor: default; }
            .meter-wrap {
              margin: 20px 0 10px;
              height: 12px;
              border-radius: 999px;
              background: rgba(255,255,255,0.08);
              overflow: hidden;
            }
            .meter-bar {
              width: 0%;
              height: 100%;
              background: linear-gradient(90deg, #34c759, #7be08f);
              transition: width 80ms linear;
            }
            .status {
              margin-top: 14px;
              font-size: 16px;
              font-weight: 600;
              min-height: 48px;
              line-height: 1.5;
            }
            .tip {
              margin-top: 14px;
              font-size: 13px;
              color: var(--muted);
              line-height: 1.45;
            }
          </style>
        </head>
        <body>
          <main class="card">
            <div class="badge" id="connBadge">已连接电脑 · 局域网直连</div>
            <h1>Sona 手机测音助手</h1>
            <p class="sub">请用 Safari 或 Chrome 打开，保持手机电量充足且不要锁屏。</p>
            <button class="btn" id="startBtn" type="button">点一下开启手机麦克风</button>
            <div class="meter-wrap" aria-hidden="true"><div class="meter-bar" id="meterBar"></div></div>
            <div class="status" id="statusText">点击上方大按钮授权麦克风，即可自动配合电脑完成测音。</div>
            <p class="tip">若刚才看到安全提示，说明正在使用本地临时加密连接，仅在您家 Wi-Fi 内传输声音。</p>
          </main>
          <script>
            (function () {
              const TOKEN = "\(escapedToken)";
              const startBtn = document.getElementById("startBtn");
              const statusText = document.getElementById("statusText");
              const connBadge = document.getElementById("connBadge");
              const meterBar = document.getElementById("meterBar");

              let audioCtx = null;
              let micStream = null;
              let sourceNode = null;
              let processorNode = null;
              let activePhase = "idle";
              let lastUploadedKey = "";
              let isCapturing = false;
              let captureChunks = [];
              let captureSamples = 0;
              let targetSamples = 0;
              let activeSampleRate = 48000;

              const PHASE_LABELS = {
                idle: "麦克风已就绪，请在电脑上点击开始测音",
                noiseCheck: "正在安静检查环境底噪，请保持安静 1 秒…",
                levelCheck: "正在检查音箱音量，请拿稳手机…",
                recordingCenter: "第 1 点：请把手机拿在平时听歌的正中位置，保持不动",
                recordingLeft: "第 2 点：请向左挪动约 30 厘米，保持不动",
                recordingRight: "第 3 点：请向右挪动约 30 厘米，保持不动",
                verifyingB: "正在自动复测校准效果，请保持手机不动…",
                done: "测音已完成！可以放下手机并在电脑上试听对比"
              };

              function setStatus(text) { statusText.textContent = text; }

              async function initMic() {
                startBtn.disabled = true;
                setStatus("正在请求手机麦克风权限…");
                try {
                  micStream = await navigator.mediaDevices.getUserMedia({
                    audio: {
                      echoCancellation: false,
                      noiseSuppression: false,
                      autoGainControl: false,
                      channelCount: 1
                    }
                  });
                  const AudioContextCtor = window.AudioContext || window.webkitAudioContext;
                  audioCtx = new AudioContextCtor();
                  if (audioCtx.state === "suspended") {
                    await audioCtx.resume();
                  }
                  activeSampleRate = audioCtx.sampleRate || 48000;
                  sourceNode = audioCtx.createMediaStreamSource(micStream);
                  await attachCaptureNode();
                  startBtn.textContent = "麦克风已开启";
                  setStatus(PHASE_LABELS.idle);
                  pollStateLoop();
                } catch (err) {
                  startBtn.disabled = false;
                  setStatus("未获取到麦克风权限，请在浏览器设置中允许访问麦克风后重试。");
                }
              }

              async function attachCaptureNode() {
                if (audioCtx.audioWorklet && window.Blob && window.URL) {
                  try {
                    const workletCode = `
                      class RawPcmCaptureProcessor extends AudioWorkletProcessor {
                        process(inputs) {
                          const ch = inputs[0] && inputs[0][0];
                          if (ch && ch.length) {
                            this.port.postMessage(new Float32Array(ch));
                          }
                          return true;
                        }
                      }
                      registerProcessor("raw-pcm-capture", RawPcmCaptureProcessor);
                    `;
                    const blobUrl = URL.createObjectURL(new Blob([workletCode], { type: "application/javascript" }));
                    await audioCtx.audioWorklet.addModule(blobUrl);
                    URL.revokeObjectURL(blobUrl);
                    processorNode = new AudioWorkletNode(audioCtx, "raw-pcm-capture");
                    processorNode.port.onmessage = (ev) => handlePcmFrame(ev.data);
                    sourceNode.connect(processorNode);
                    return;
                  } catch (_) {
                    // Fallback to ScriptProcessorNode below for older mobile browsers.
                  }
                }
                const sp = audioCtx.createScriptProcessor(4096, 1, 1);
                sp.onaudioprocess = (ev) => {
                  const input = ev.inputBuffer.getChannelData(0);
                  handlePcmFrame(new Float32Array(input));
                };
                sourceNode.connect(sp);
                sp.connect(audioCtx.destination);
                processorNode = sp;
              }

              function handlePcmFrame(float32Chunk) {
                let sum = 0;
                for (let i = 0; i < float32Chunk.length; i++) {
                  sum += float32Chunk[i] * float32Chunk[i];
                }
                const rms = Math.sqrt(sum / Math.max(1, float32Chunk.length));
                const pct = Math.min(100, Math.max(2, Math.round(rms * 320)));
                meterBar.style.width = pct + "%";

                if (!isCapturing) return;
                captureChunks.push(float32Chunk);
                captureSamples += float32Chunk.length;
                if (captureSamples >= targetSamples) {
                  finishCaptureAndUpload();
                }
              }

              function beginCapture(phase, durationSeconds) {
                isCapturing = true;
                activePhase = phase;
                captureChunks = [];
                captureSamples = 0;
                targetSamples = Math.max(1, Math.round(durationSeconds * activeSampleRate));
                setStatus(PHASE_LABELS[phase] || "正在采集声音，请保持不动…");
              }

              async function finishCaptureAndUpload() {
                isCapturing = false;
                const phaseToSend = activePhase;
                const merged = new Float32Array(targetSamples);
                let offset = 0;
                for (const chunk of captureChunks) {
                  const take = Math.min(chunk.length, targetSamples - offset);
                  if (take > 0) {
                    merged.set(chunk.subarray(0, take), offset);
                    offset += take;
                  }
                  if (offset >= targetSamples) break;
                }
                captureChunks = [];
                setStatus("正在回传声音到电脑…");
                try {
                  const url = `/api/audio?t=${encodeURIComponent(TOKEN)}&phase=${encodeURIComponent(phaseToSend)}&sr=${encodeURIComponent(activeSampleRate)}`;
                  const resp = await fetch(url, {
                    method: "POST",
                    headers: { "Content-Type": "application/octet-stream" },
                    body: merged.buffer
                  });
                  if (resp.ok) {
                    setStatus("已回传完成，等待电脑下一步指示…");
                  } else {
                    setStatus("回传失败，请保持手机与电脑在同一 Wi-Fi 后重试。");
                  }
                } catch (_) {
                  setStatus("网络暂时中断，正在等待重新连接电脑…");
                }
              }

              async function pollStateLoop() {
                while (true) {
                  try {
                    const resp = await fetch(`/api/state?t=${encodeURIComponent(TOKEN)}`, { cache: "no-store" });
                    if (resp.ok) {
                      connBadge.textContent = "已连接电脑 · 局域网直连";
                      const data = await resp.json();
                      const phase = data.phase || "idle";
                      const seq = String(data.sequence || 0);
                      const key = phase + ":" + seq;
                      if (phase === "idle" || phase === "done") {
                        if (!isCapturing) setStatus(PHASE_LABELS[phase] || "");
                      } else if (!isCapturing && key !== lastUploadedKey) {
                        lastUploadedKey = key;
                        beginCapture(phase, Number(data.durationSeconds || 4.5));
                      }
                    }
                  } catch (_) {
                    connBadge.textContent = "等待重新连接电脑…";
                  }
                  await new Promise((r) => setTimeout(r, 300));
                }
              }

              startBtn.addEventListener("click", initMic);
            })();
          </script>
        </body>
        </html>
        """
    }

    private static func escapeForJS(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\r", with: "")
    }
}
