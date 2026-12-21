# A3 Acoustic Calibrator 真实测试验证体系与端到端门禁规约

本文档定义 A3 Acoustic Calibrator（macOS 低频声学校准工具）的 **4 层不可绕过真实测试验证体系**，用于彻底阻断“全 Mock 单测全绿，但真实 macOS 硬件、异构采样率（192 kHz DAC + 48 kHz Mic）、CoreAudio Process Tap、LAN HTTPS 或打包 `.app` 运行时崩溃或静默失效”的假通过问题。

---

## 1. 退出码与总体判定语义

一键门禁脚本 `scripts/run_real_verification.sh` 及内置自检入口 `A3AcousticCalibrator --run-real-selftest` 严格遵守以下三态退出码：

| 退出码 | 总体判定 (`overall_status`) | 精确语义 | 允许放行？ |
| :---: | :--- | :--- | :---: |
| **`0`** | **`PASS`** | 全部 4 层（构建打包、物理闭环 DSP、LAN HTTPS 实测、实机硬件采集与 Process Tap、多态 GUI 存活、崩溃与日志审计）均真实通过，零 `fail`、零 `tcc_blocked`。 | **是** |
| **`1`** | **`FAIL`** | 存在至少一项真实代码、编译、打包、DSP 数值、LAN 通信、GUI 进程存活、崩溃报告或系统日志断言失败。即使同时存在 TCC 阻塞，只要有任一真实缺陷，也必须返回 `1`。 | **否** |
| **`2`** | **`BLOCKED_TCC`** | **零**代码/构建/DSP/LAN/GUI/崩溃/日志缺陷，但当前执行环境（例如无头终端、SSH、CI 或未授权 Terminal）缺少 macOS 麦克风（Microphone）或系统音频捕获（System Audio Recording Only）TCC 授权，导致 Layer 3 硬件采集/Tap 检查返回 `tcc_blocked`。 | **否（需用户授权后复跑）** |

> **铁律**：当结果为 `BLOCKED_TCC`（退出码 `2`）时，报告中**必须**醒目标注 `BLOCKED_TCC` 并给出 macOS 系统设置授权步骤与复跑命令，**严禁**降级、忽略或标绿为 `PASS`。

---

## 2. 四层真实测试验证门禁定义

### Layer 1 — 真实声学物理仿真闭环测试（`swift test`）

* **测试范围**：完整执行 `swift test`，覆盖既有全部单元测试以及真实物理闭环测试 `Tests/AudioEngineTests/RealAcousticPhysicsClosedLoopTests.swift` 与 `Tests/AudioEngineTests/HeterogeneousPipelineTests.swift`。
* **物理仿真链路**：
  1. 真实调用 `SweepGenerator` 在 **192 kHz** 播放采样率下生成双扫频激励信号。
  2. 构造真实双峰房间脉冲响应（**55 Hz +11.0 dB** 主共振峰与 **118 Hz +8.0 dB** 次共振峰，外加合理底噪），经 IIR 房间卷积 + 抗混叠低通滤波与 4:1 下采样模拟 **192 kHz DAC 播放 → 48 kHz 麦克风录音** 异构链路。
  3. 真实经过 `DefaultCalibrationAcousticAnalyzer`（真实 `Deconvolver` + `SignalQualityGate` + `PEQSolver`）解卷积并求解 PEQ 滤波器。
  4. 真实将求解预设下发至 `RealtimeDSPEngine` / `CRealtimeDSP`（192 kHz C 语言实时二阶滤波器），对激励信号进行实时滤波后再次通过房间卷积与 48 kHz 下采样得到 B 态复测录音。
  5. 真实经过 `ClosedLoopRefiner.verifyAndRefine` 完成 B 态物理闭环复测与残差精修，并用 `LoudnessMatcher` 校验宽带响度对齐。
* **硬断言阈值**：
  * **主峰削减幅度**：`>= 5.0 dB`（55 Hz 附近主驻波峰在 B 态物理复测中真实衰减至少 5.0 dB，`effectivePeakReductionDB <= -5.0`）。
  * **中高频保真度（400 Hz – 4 kHz）**：最大绝对偏差 `<= 0.3 dB`（确认低频 Cut-Only PEQ 不污染中高频）。
  * **响度对齐误差**：开启 `loudnessAlign` 后的宽带粉红噪声 A/B RMS 响度差 `<= 0.5 dB`。
  * **平直房间防误切**：无驻波平直房间（+ 底噪）经完整闭环后 `flatRoomBypass == true`、`verified == true`、最大衰减 `< 2.0 dB`、400 Hz–4 kHz 偏差 `<= 0.3 dB`。

### Layer 2 — 真实 LAN HTTPS 手机麦克风端到端实测（`scripts/verify_lan_mic_live.py`）

* **测试范围**：真实拉起打包 `.app` 的 `--serve-lan-mic-selftest` 模式（运行真实 `NWListener` + `SelfSignedTLSIdentity` 自签名 TLS 证书），使用真实 Python `ssl` + `http.client` TLS 客户端验证：
  1. **非法 / 缺失 Token 拦截**：无 `t` 参数或错误 `t` 参数访问 `/status`、`/api/state`、`/api/audio`，必须返回 HTTP `401` 或 `403`。
  2. **合法 Token 状态查询**：携带合法 `t` 访问 `GET /status?t=<token>` 与 `GET /api/state?t=<token>`，必须返回 HTTP `200` 且包含有效 JSON 状态（`phase`、`sequence`、`durationSeconds`）。
  3. **>= 1 MB 真实 PCM 流式上传与完整性核对**：上传 `>= 1,048,576` 字节（实测 300,000 个 Float32 采样 = 1,200,000 字节 ≈ 1.14 MiB）真实多频声学 PCM 数据至 `POST /api/audio`，必须返回 HTTP `200`，且 ACK 返回及服务端 `receiveAudioBuffer` 消费端收到的采样数与 **SHA-256 校验和** 100% 精确匹配。
  4. **超时与断连恢复**：先后模拟（a）声明大 `Content-Length` 但半包中途断连、（b）发送不完整 HTTP 头并触发客户端超时断连；随后立即发起合法 `/status` 与 PCM 上传，服务端必须零崩溃、零死锁，完整恢复并返回 HTTP `200` 及精确校验和。

### Layer 3 — 打包 `.app`/`.dmg` + 实机自检 + 多态 GUI 存活门禁

1. **真实打包与镜像完整性**：
   * 执行 `./scripts/package_app.sh` 生成 `dist/A3AcousticCalibrator.app` 与 `dist/A3AcousticCalibrator.dmg`。
   * 执行 `hdiutil verify dist/A3AcousticCalibrator.dmg` 验证磁盘镜像校验和通过。
2. **实机 CoreAudio / AudioQueue 自检**：
   * 运行 `dist/A3AcousticCalibrator.app/Contents/MacOS/A3AcousticCalibrator --run-real-selftest`，解析 JSON 报告。
   * 如实记录 `devices`、`localMicCapture`、`processTap`、`lanWebMic`、`heterogeneousClosedLoop192kTo48k` 每项的 `passed` / `failed` / `tcc_blocked` 状态、真实输出/输入设备名称与硬件采样率。
   * 任一项为 `failed` 直接触发总体 `FAIL`（退出码 `1`）；仅硬件采集/Tap 因权限不足返回 `tcc_blocked` 时记为 `BLOCKED_TCC`（退出码 `2`）。
3. **打包 `.app` 多态 GUI 进程存活校验**：
   * 依次真实拉起打包 `.app` 的 5 个关键 GUI 快照状态：`onboarding`、`empty`、`wizard-qr`、`wizard-verify`、`active-ab`。
   * 每个状态启动后等待窗口初始化稳定，断言进程存活（未提前退出或触发崩溃信号），随后发送 `SIGTERM` 验证干净退出。


4. **真播音 → 空气 → 真录回与非快照真实向导全链路（Layer 3c，`--run-live-acoustic-wizard-test`）**：
   * 真实通过 `ProcessTapController` 往物理输出设备播放 1.8s `-12 dBFS` 粉红噪声、4.45s 对数扫频与 3.0s 低频参考试听曲（A → B 实时切换），同时使用 `LocalMicCapture` 真实录下房间空气声音。
   * 硬断言：输出端非零缓冲、零格式错误、`tapOutputPeak > 0.02`；播音期间麦克风电平相对安静底噪抬升 `>= 3.0 dB`（确认声音真实从音箱播出且被麦克风听见；若佩戴耳机导致空气耦合低于 3 dB 如实标为 `ACOUSTIC_COUPLING_LOW` 退出码 `2`）；非快照模式 `AppViewModel` 真实走通 `bootstrap()` → `startWizard()` → `selectMicSource(.builtInMac)` → `beginEnvironmentCheck()` 并进入 `.measuringPoint(.center)`。

### Layer 4 — 崩溃看门狗与 macOS Unified Log 审计

1. **崩溃报告看门狗**：
   * 对比验证运行前后的 `~/Library/Logs/DiagnosticReports/*A3AcousticCalibrator*` 文件列表。
   * **硬断言**：运行窗口内 **零新增** `.ips` / `.crash` 崩溃报告。
2. **macOS Unified Log 错误审计**：
   * 执行 `log show --last 2m --style compact --predicate 'process == "A3AcousticCalibrator"'`（同时结合运行起始时间戳过滤）。
   * **硬断言**：日志中 **零** `NSException`、**零** `SIGABRT`、**零** `EXC_BAD_ACCESS`、**零** `-10868`（`kAudioUnitErr_FormatNotSupported`）、**零** `-10877`（`kAudioUnitErr_InvalidElement` / AUHAL 格式错误）。

---

## 3. 禁止事项（反空心验证铁律）

1. **严禁把 Mock 单测当作端到端放行证据**：任何只跑 `swift test` 中的 Mock 测试而跳过 Layer 2–4 实机验证的结果，一律不得作为发布或验收放行依据。
2. **严禁吞错或伪造通过**：禁止使用 `|| true` 掩盖非预期失败、禁止在脚本中静默吞掉非零退出码、禁止为让测试通过而放宽或删除已有断言阈值。
3. **严禁伪装 TCC 阻塞为 PASS**：当 `localMicCapture` 或 `processTap` 返回 `tcc_blocked` 时，禁止输出 `PASS` 或返回退出码 `0`。
4. **严禁削弱已有测试**：扩展 Layer 1 测试只能新增或增强断言，不得删除、跳过或弱化现有测试目标中的任何用例。
5. **严禁并发执行重型验证**：本机执行全量测试、打包、实机自检与 GUI 启动校验必须严格串行，防止音频硬件设备争抢与日志串扰。

---

## 4. 一键运行与报告产物

```bash
./scripts/run_real_verification.sh
```

执行完成后自动生成结构化报告：
* 机器可读 JSON：`dist/real-verification-report.json`
* 人类可读 Markdown：`dist/real-verification-report.md`

若退出码为 `2`（`BLOCKED_TCC`），请在 macOS **系统设置 → 隐私与安全性** 中为运行终端及 `A3AcousticCalibrator.app` 开启 **麦克风** 与 **录屏与系统录音（仅系统音频录音）** 权限，然后重新运行 `./scripts/run_real_verification.sh`。

### Layer 3d：真实窗口全链路交互与三点实测闭环（`--run-live-gui-e2e`）
- **不启用 `--snapshot`**，正常打开 `A3AcousticCalibrator.app` 真实 `NSWindow`。
- 通过 macOS 原生 `AXUIElementPerformAction(kAXPressAction)` 真实点击窗口内每个 SwiftUI 按钮：引导页授权（`去授权`）→ 进入向导（`开始一键校准`）→ 选麦（`Mac 麦克风`）→ 环境体检（`开始安静度与音量体检`，真播粉红噪声 + 真录回）→ 真实三点扫频测音（第 1/2/3 处）→ 真实 PEQ 求解与闭环复测 → A/B 工作台点击`试听参考曲`并实时切换`原声`/`已校准`。
- 每一步均保存实时窗口渲染截图至 `dist/gui-e2e/*.png`，并输出结构化报告 `dist/gui-e2e/live-gui-e2e-report.json`。
