# AGENTS.md — A3 Acoustic Calibrator

## 目标环境与构建约定
- 目标运行环境：macOS 27.4 (arm64)，本机工具链为 Swift 6.4.4 CommandLineTools（`swift build` / `swift test` / `swiftc` / `clang` / `hdiutil` / `codesign`，无完整 Xcode.app）。
- 文件结构规范：单个源文件保持聚焦与模块化（推荐 ≤ 250 行，硬上限 ≤ 500 行）。
- 终端零门槛原则：最终交付为可双击运行的 `.app` / `.dmg`，用户全程零命令行、零第三方软件手动安装、零技术术语。

## 音频实时性与闭环校准工程门禁
- CoreAudio 实时回调线程（IOProc / RenderCallback）必须严格无锁、无堆内存分配、无 Objective-C/Swift 运行时派发，且具备 A/B 30ms 无爆音淡变、响度对齐与异常退出自动恢复原声机制。
- 校准引擎必须实现 **A/B 闭环实测验证（Closed-Loop Verification）**：在原声 A 态测得基线 $H_A(f)$ 并挂入初版 B 态滤波器后，必须在真实播放链路开启 B 态的情况下复测 $H_B(f)$，校验 DSP 链路真实生效并基于残差自动收敛微调（最多 1–2 轮），不得仅靠理论预测曲线交付。
- 所有单元测试与集成测试必须包含真实断言，严禁空心测试或条件跳过断言。
- 任何原生 macOS UI 改动验收必须抓取真实窗口/菜单栏弹窗渲染像素并目视复查，严禁用 Web 截图替代，截屏失败一律判 `VISUAL_UNVERIFIED / BLOCKED`。
