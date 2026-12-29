<p align="center">
  <img src="Resources/AppIcon-1024.png" width="112" height="112" alt="DjiMic App Icon" />
</p>

# DjiMic v1.0.0

原生 macOS 菜单栏工具（SwiftUI `NSPopover`）：蓝牙直连 **DJI Mic 2**（兼容 DJI Mic Mini），实时解码 **48 kHz 高清 LC3 音频**送入 `BlackHole 2ch` 给豆包输入法转写，内置**防吞字预录缓冲与精确尾音排空**，并将发射器**降噪键（电源键短按）**统一映射为**单键三手势**，零机身内录垃圾文件。

> 完整需求规格、硬件协议实测、Antigravity / Codex 快捷键与 AX 规则以及历史联调记录见：[docs/REQUIREMENTS.md](docs/REQUIREMENTS.md) ｜ 当前状态总账见：[docs/STATUS.md](docs/STATUS.md)

## 核心特性（v1.0.0）

1. **48 kHz 高清音频直通 + 零吞字预录缓冲**：严格通过标准 SDP SPP 服务（`UUID 0x1101`，Mic 2 RFCOMM 10）直连，内置 Google `liblc3 v1.1.3` + 23 Hz DC 阻塞高通（直流偏移 `-84.7 dB`）+ 16 帧原生 PLC + `1x/2x/4x/6x` 增益 + `3.5s` 滚动预录缓冲（`350ms` 启动静音门控防回声 + `5ms` 淡入 + `+250ms` 尾音排空），强绑定 `BlackHole 2ch` 且自动拦截 DJI HFP 抢占默认输入/输出。
2. **降噪键单键三手势（约 `0.5s` 节奏轻按 `哒-哒`）**：
   - **单击**：切换说话（按下即说零吞字 + 右 Option `0x00080040` 长按说话 + **Smart AX 智能自动回车**，最长等待 6.5s 直至长语音上屏稳定后自动发送，键鼠介入自动取消）。
   - **双击**：在 **Antigravity ↔ Codex** 之间一键切换前台焦点并自动将输入光标聚焦至聊天输入框（默认；也可设为 `↩ 回车` / `⌘↩ Codex排队` / `关闭`）。
   - **三击**：通过 `AXUIElement` 安全撤回 Antigravity / Codex 最新一条排队消息（无排队或通用应用自动回退 **`⌘ + Z`** 撤销；也可设为急停 `⌃C / Esc×2` 或清空 `⌘A⌫`）。
3. **极简原生菜单栏面板与官方应用图标**：~320pt 毛玻璃 `NSPopover`（官方 macOS HIG 图标 + 蓝/橙呼吸 LED、仅展开时 18Hz 零空载 VU 电平表、条件告警与一键修复豆包音频通道、默认折叠 `高级 ⚙` 抽屉、右键快捷菜单），内置 `AppIcon.icns`（系统设置隐私列表完整显示图标）与 `LocalDev` 持久代码签名保留 macOS 权限。

## 前置要求

- macOS 14+（Apple Silicon）
- 已安装 [BlackHole 2ch](https://existential.audio/blackhole/)
- 在菜单栏面板一键直达「系统设置 → 隐私与安全性」授予 **蓝牙** 与 **辅助功能** 权限

## 安装与使用路径

- **推荐安装路径**：`/Applications/DjiMic.app`（构建后 `ditto build/DjiMic.app /Applications/DjiMic.app && open /Applications/DjiMic.app`）
- **运行日志路径**：`~/Library/Logs/DjiMic/djimic.log`
- **项目文档索引**：
  - 完整需求规格与联调归档：[docs/REQUIREMENTS.md](docs/REQUIREMENTS.md)
  - 项目状态总账与实机证据：[docs/STATUS.md](docs/STATUS.md)
  - 验收测试计划：[docs/ACCEPTANCE_PLAN.md](docs/ACCEPTANCE_PLAN.md)

## 构建与测试

```bash
chmod +x scripts/build-app.sh
./scripts/build-app.sh
ditto build/DjiMic.app /Applications/DjiMic.app
open /Applications/DjiMic.app
```

## 开源协议与致谢（License & Credits）

- **DjiMic** 采用 **MIT License** 开源发布，详见 [LICENSE](LICENSE)。
- 内置未修改的 **Google `liblc3` v1.1.3**（[Vendor/liblc3/LICENSE](Vendor/liblc3/LICENSE)，采用 **Apache License 2.0**）。
- 音频环回依赖用户自行安装的 macOS 虚拟声卡驱动 **[BlackHole 2ch](https://existential.audio/blackhole/)**（本仓库不打包分发）。
- 协议解析思路受开源项目 **[Misakago/dji-vibe-mic](https://github.com/Misakago/dji-vibe-mic)**（MIT License）启发。
