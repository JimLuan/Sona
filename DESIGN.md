# DESIGN.md — A3 声学校准（原生 macOS 设计系统）

> 统一工程标识：`A3 声学校准` · `A3AcousticCalibrator.app` · `com.a3acoustic.calibrator`
> 适用平台：macOS 15+（验证目标 macOS 27.4 arm64，SwiftUI + AppKit，零第三方 UI/图表依赖）

## 1. 设计气质与材质层级
- **定位**：当代声学仪器的克制与温度——贴合原生 macOS 桌面质感，拒绝霓虹赛博风、拒绝玻璃叠玻璃（glass-in-glass）、拒绝多层重阴影。
- **窗口结构**：
  - 主窗口：隐藏标题文字的原生统一标题栏（`.windowStyle(.hiddenTitleBar)`），默认尺寸 `520 × 680 pt`（最小 `480 × 620 pt`），默认尺寸下关键主流程不出现裁切或被迫滚动。
  - 菜单栏常驻入口：采用 AppKit `NSStatusItem` + `NSPopover` 承载 SwiftUI `MenuBarPopoverView`（宽 `300 pt`，高自适应约 `250–280 pt`），支持 `--snapshot-state menubar-popover` 可编程弹出抓图。
- **卡片层级**：单一内容卡片层级 + `0.5 pt` 细腻描边（`strokeSubtle`），严禁卡片嵌套卡片造成视觉拥挤。

## 2. 语义色彩 Token（亮 / 暗模式自适应）

| Token | 亮色模式 (Light) | 暗色模式 (Dark) | 用途 |
| :--- | :--- | :--- | :--- |
| `surfaceCanvas` | `#F5F6F8` | `#18191C` | 主窗口画布底色 |
| `surfaceCard` | `#FFFFFF` | `#23252A` | 主内容卡片底色（单一层级） |
| `surfaceControl` | `#ECEEF2` | `#2E3138` | 分段器轨道、次要胶囊底色 |
| `strokeSubtle` | `rgba(0,0,0,0.08)` | `rgba(255,255,255,0.10)` | 卡片与按钮 `0.5 pt` 细边框 |
| `textPrimary` | `#111318` (`Color.primary`) | `#F3F5F8` (`Color.primary`) | 主标题、核心状态 |
| `textSecondary` | `#5C6270` (`Color.secondary`) | `#9CA3B2` (`Color.secondary`) | 说明文案、分区标注 |
| `accentCalibrated` | `#168A7A` | `#2EC4B0` | 「已校准」激活态、校准后实测曲线 $H_B(f)$ |
| `accentBefore` | `#D96B43` | `#EC865E` | 校准前实测曲线 $H_A(f)$、轰头削峰填充 |
| `statusWarning` | `#C77B14` | `#F0A53A` | TCC 权限恢复卡片、环境太吵/未连接提示 |
| `statusDanger` | `#D13438` | `#F25C61` | 彻底卸载确认按钮 |

## 3. 字体、字号与间距规范
- **字体栈**：系统默认 `.system(..., design: .default)`（SF Pro + PingFang SC）；所有数字（百分比、倒计时、专业抽屉坐标与参数）必须加 `.monospacedDigit()` 防跳动。
- **字阶**：
  - 页面主标题：`20 pt` Semibold（行距 `+4 pt`）
  - 卡片标题 / 核心状态：`15 pt` Semibold
  - 正文与按钮文字：`13 pt` Regular / Medium
  - 辅助说明与图例：`11.5 pt` Regular（硬底线 `>= 11 pt`）
- **间距与圆角**：
  - 窗口内边距：左右/底部 `20 pt`，顶部预留 `36 pt` 避让 macOS 交通灯
  - 卡片间距：`14 pt`；卡片内边距：`16 pt`
  - 圆角：外层卡片 `14 pt`，大号分段器 / 主 CTA（高 `44 pt`）`10 pt`，内部小按钮 / 胶囊 `8 pt`
  - 顶部同级图标按钮严格等宽高（`28 × 28 pt`）
- **动效**：统一使用 `.animation(.snappy(duration: 0.24, extraBounce: 0.0), value: ...)`，禁止无阻尼弹跳或 `> 0.4 s` 迟滞过渡。

## 4. 图形与特殊组件规范
- **双曲线画布（`148 pt` 高，纯 SwiftUI `Canvas`）**：
  - 校准前实测 $H_A(f)$：`1.75 pt` 半透明/虚线（`accentBefore`, opacity `0.85`）；校准后实测 $H_B(f)$：`2.5 pt` 圆头实线（`accentCalibrated`）。
  - 仅在 `20–300 Hz` 且 $H_A(f) > H_B(f)$ 区域填充柔和垂直渐变（`accentBefore 0.18` → `accentCalibrated 0.06`）。
  - 主视图仅显示自然分区标签（`超低音` / `易轰头低音` / `温暖低音` + `人声与高频原味保留`）；完整对数坐标与 Biquad 参数表折叠在默认收起的「专业曲线详情」抽屉中。
- **手机扫码二维码**：`180 × 180 pt`，`14 pt` 留白，暗色模式下底板仍强制纯白，使用 `CIQRCodeGenerator` 最近邻放大；指引文案统一为「用手机自带相机扫码并用 Safari / Chrome 打开」，附 1 句自签名证书“继续访问”人话说明。

## 5. 零术语文案约束与统一度量口径
- **严禁出现在主界面/向导/菜单栏/报错卡片的术语**：`Process Tap`、`Aggregate Device`、`TCC`、`全零帧`、`Biquad`、`IIR`、`PEQ`、`Q 值`、`FFT`、`脉冲响应`、`SNR`、`相干度`、`Device UID`。
- **统一替代人话**：`系统声音优化通道`、`系统暂未放行声音权限`、`声学优化方案`、`轰头低音 / 嗡嗡声`、`房间声学扫描`、`环境太吵 / 突发杂音干扰`、`自动复测并微调校准效果`、`已绑定的音箱`。
- **统一测音口径**：3 点移距统一 `30 cm`；音量体检信号统一 `1.0 s -18 dBFS 粉红噪声`；三档强度文案固定为 `柔和` / `标准` / `强力去轰头`。
