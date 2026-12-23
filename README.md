# Sona · 房间声学校准

> **License**: [MIT + NO CLAUDE License (MITNC-1.0)](./LICENSE) (`LicenseRef-MITNC-1.0`) · **Platform**: macOS 15.0+ (Apple Silicon)

免费的 macOS 原生系统级音箱声学校准工具。针对桌面及房间声学环境下的低频驻波与轰头问题，不需要折腾 REW、不需要买专业测量麦、不需要装虚拟声卡，一键测音即可让全系统外接音箱实时生效。

<p align="center">
  <img src="docs/screenshots/sona-workspace.png" alt="Sona · 房间声学校准主界面" width="460" />
</p>

## 核心能力

- **多种麦克风零门槛测音**：自动优先调用 iPhone 连续互通麦克风，支持手机扫码局域网网页麦、USB 测量麦，也支持 Mac 内置麦克风兜底补偿。
- **A/B 闭环实测与残差自动微调**：对数扫频测量房间低频响应 → 生成只削峰（Cut-Only）最小相位 PEQ → 自动开启校准复测残差并微调至收敛。
- **全系统无感实时生效**：基于 macOS 原生 `CoreAudio Process Tap` 与实时 C DSP，不安装任何系统虚拟声卡驱动；支持响度对齐 A/B 即时对比试听。
- **设备自动绑定与彻底卸载**：只对已校准的外接音箱生效，切回耳机或 Mac 内置扬声器自动旁路；支持一键恢复原声与彻底清除所有配置。
- **100% 纯本地运行**：无账号、无订阅、不联网、不保存也不上传任何录音。

## 系统要求

- **芯片**：Apple Silicon（M1 / M2 / M3 / M4 系列）
- **系统**：macOS 15.0（Sequoia）及以上（依赖 CoreAudio Process Tap API）
- **适用人群**：外接桌面音箱 / 条形音箱，感觉低频发闷、轰头或人声浑浊的 Mac 用户；如果你主要用耳机，或已在使用 REW / Sonarworks 等专业声卡方案，不需要本工具。

## 下载与安装

前往本仓库的 **Releases** 页面下载最新的 `Sona-1.0.0-arm64.dmg`，打开后将 `Sona.app` 拖入「应用程序（Applications）」文件夹。

> **首次打开提示“Sona 已损坏，无法打开”怎么办？**
>
> 本项目目前为个人免费开源发布，尚未购买 Apple Developer 公证证书，macOS 会默认拦截从网络下载的未公证应用。拖入「应用程序」后，打开「终端」执行以下一行命令解除下载隔离标记，即可正常双击打开：
>
> ```bash
> xattr -cr /Applications/Sona.app
> ```
>
> 如果不想运行终端命令，也可以直接克隆本仓库在本地编译打包。

## 从源码编译

需要 macOS 15.0+ 及 Swift 6 Command Line Tools：

```bash
# 运行单元测试
swift test

# 构建并打包 dist/Sona.app 与 dist/Sona-1.0.0-arm64.dmg
./scripts/package_app.sh
```

## 许可协议

本项目采用 **[MIT + NO CLAUDE License (MITNC-1.0)](./LICENSE)**（SPDX 标识：`LicenseRef-MITNC-1.0`，源自 `the-shop/mitnc`）。

这是一份基于 MIT 的源码可用（source-available）协议：除 Anthropic, PBC 及其关联产品、爬虫与训练管线外，任何个人与组织均可按标准 MIT 条款自由使用、修改、分发和商用。
