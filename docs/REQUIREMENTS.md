# DjiMic v1.0.0 完整需求规格与联调归档（REQUIREMENTS）

> 版本：`v1.0.0`（Build `14`）
> 最后更新：`2026-12-29`
> 适用平台：macOS 14+（Apple Silicon M4 Mac 实机验收，安装路径 `/Applications/DjiMic.app`）
> 相关文档：[README.md](../README.md) ｜ [STATUS.md](STATUS.md) ｜ [ACCEPTANCE_PLAN.md](ACCEPTANCE_PLAN.md)

---

## 1. 产品目标与总体架构

**DjiMic** 是专为 macOS 语音输入工作流打造的轻量级原生菜单栏工具：无需插入 USB 接收器，直接通过蓝牙 Classic SPP 接收 **DJI Mic 2**（兼容 DJI Mic Mini）的 **48 kHz 高清 LC3 语音流**，注入 `BlackHole 2ch` 虚拟声卡供**豆包输入法（DoubaoIme）**高保真转写；同时将发射器实体**降噪键（电源键短按）**统一映射为**单键三手势**（单击说话、双击切换 Antigravity ↔ Codex 焦点、三击撤回最新排队消息或 `⌘Z` 撤销），彻底摆脱鼠标操作与机身内录垃圾文件。

```
DJI Mic 2 (BT Classic SPP UUID 0x1101 / RFCOMM ch 10, MTU=667)
  ├── 5ms / 111B LC3 帧 (200 fps)
  │     → DjiSppParser (0xAA..0xA5 拆包 & 重同步)
  │     → Lc3AudioDecoder (liblc3 v1.1.3 + 23Hz DC 阻塞 HPF + 16 帧原生 PLC + 1x/2x/4x/6x 增益 + C1 软削波)
  │     → PreRollAudioBuffer (3.5s 滚动防吞字预录缓冲 + 5ms 线性淡入)
  │     → AudioRingBuffer (待机 600ms 低延迟 / 说话预录模式 4.5s 零裁切 + 350ms 启动静音门控 + 精确尾音排空)
  │     → BlackHoleBridge (HALOutput 强绑定 BlackHole 2ch, 48kHz Float32 2ch, 双向解静音满音量)
  │     → 豆包输入法 (BlackHole2ch_UID → 16kHz ASR)
  │
  └── 22B `55 16` CRC-8 状态包 (精确 50 帧 / 250ms 节拍)
        → ButtonGestureEngine (70ms 防抖 + 850/1100/1400ms 滑动窗口 + 奇偶解耦)
        → 单击：右 Option 长按说话 + Smart AX 文本上屏智能自动回车 (最长等 6.5s)
        → 双击：Antigravity ↔ Codex 焦点切换并自动将输入光标聚焦至聊天输入框（或 Return / ⌘Return）
        → 三击：AXUIElement LIFO 撤回最新排队消息（无排队自动回退 ⌘Z）
```

---

## 2. 经实机验证的硬件协议与音频核心事实

| 项目 | 实测结论与关键参数 | 工程落点 |
| --- | --- | --- |
| **标准蓝牙通道** | 严格仅查 SDP 标准串口服务 `UUID 0x1101`（Mic 2 为 **RFCOMM ch 10**，Mic Mini 为 **ch 12**），严禁探测私有未公开通道 | `DjiBluetoothLink.swift` |
| **`MTU=667` (200fps) vs `MTU=666` (130fps)** | 当 DJI Mic 2 先建立 HFP SLC（由发射器创建 RFCOMM L2CAP MUX）后再开 ch 10 时协商 **`MTU=667`**，连续 5+ 分钟稳定 **`200.0 fps`、0 断流**；若主机抢先在裸 ACL 上发起 `PSM=0x0003` 则协商 **`MTU=666`** 并落入 `~450ms` 周期性卡顿（`~125–135 fps`） | 启动前等待 CoreAudio 出现 DJI HFP 端点（最长 12s 兜底）；检测到 `MTU<667` 且真实单调 `fps<175` 时在非说话态最多执行 1 次受控重开，持续降级时在面板告警提示重启 Mic 2 电源 |
| **`55 16` 状态包节拍** | 每帧 `b[11]` 携带 1 字节，22 字节有效状态包 + 28 帧 `0x04` 填充 = 精确 **50 帧周期**；200fps 下严格对齐 **`250.0 ms`（4 Hz）网格**，真机实测人工双击间隔 **`749 ms`（3 槽）与 `985 ms`（4 槽）**，而最短实测语音（“测试一下”）为 `2513 ms`；CRC-8 初值 `0x77`、反射多项式 `0x8C` | `DjiSppParser.swift`；连击防抖 `70ms`（`<92ms` 突发最小间隔），滑动窗口默认 **`1100ms`**（稳定覆盖 2–4 槽 `500/750/1000ms` 物理间隔，远低于真实说话 `>=2.5s`），可选 `850 / 1100 / 1400ms` |
| **硬件 DC 偏移** | Mic 2 原始 1x LC3 解码流自带约 `-0.00247`（`-52.1 dBFS`）恒定直流偏移，2x 放大后达 `-0.0049`（`-46.2 dBFS`） | 在增益与限幅**之前**串联一阶高通 DC 阻塞器（`R=0.997`，48kHz 下 `-3dB ≈ 23 Hz`），实机将 BlackHole DC 偏移压至 **`-84.7 dBFS`** |
| **6 帧突发丢包隐藏** | 早期 `stride > 5` 触发 `dji_lc3_reset` 清空 MDCT 重叠相加状态并产生 30ms 硬零洞 | 启用 `liblc3` 原生衰减 PLC 至多 **16 帧（80ms）**，仅在 `>80ms` 断流时重置解码器 |
| **BlackHole 2ch 与防 HFP 抢占** | 必须同时保证 BlackHole 2ch 的 **Output 与 Input** 双方向（el `0/1/2`）非静音、满音量 `1.0`、名义采样率 `48000 Hz`；蓝牙重连时 macOS 易将默认输入/输出/提示音切至 DJI 16kHz HFP（-120dB 静音且打断 SPP） | `BlackHoleBridge.swift` 强绑定 HALOutput（绝不外放至扬声器），自动拦截 DJI HFP 抢占默认输入/输出/提示音并恢复用户原输出设备 |
| **豆包输入法右 Option 语义** | 实机反编译与 MMKV 配置解码证实：本机豆包仅开启长按快捷键 `asrLongPressShortcutKeyCode = 61`（`kVK_RightOption`）、`modifierFlags = 0x0008_0040`（`.option | NX_DEVICERALTKEYMASK`）、`asrShortcutKeyCode = -1`（单击禁用），长按门槛 **`>= 150ms`**；13/13 实测 `Right Option Down → coreaudiod BlackHole2ch StartIO` 延迟为 **`138–317ms`（中位 `168ms`、P90 `251ms`）** | 默认快捷键模式设为 **`.rightOptionHold`**（含 v0.1 旧配置一次性自动迁移）；启用**防吞字预录缓冲**（`PreRollAudioBuffer` + `350ms` 启动静音门控 + 5ms 淡入注入 + `+250ms` 尾音排空，上限 `2.2s`），彻底消除 `1100ms` 连击窗与豆包 `StartIO` 导致的开头丢字，且零回声、零爆音 |
| **豆包 `coreaudiod` 失效端口检测** | 若 `coreaudiod` 重启晚于 `DoubaoIme`，旧进程持有的 `BlackHole2ch_UID` 代理对象会因 `MACH_SEND_INVALID_DEST` 导致 0 录音会话 | 通过 `sysctl(KERN_PROC_ALL)` 对比进程启动时间，检测异常后在面板展示一键「重启豆包」按钮 |
| **持久化代码签名与 TCC** | 每次 ad-hoc 签名变更 CDHash 会重置 macOS 辅助功能（AX）与蓝牙 TCC 授权 | `scripts/build-app.sh` 自动优先选用 `Apple Development` / 本地自签证书 `"LocalDev"`（亦可经 `DJIMIC_SIGN_IDENTITY` 指定）并固定 `--identifier com.laomo.djimic`，保留跨版本 TCC 授权 |
| **官方 macOS HIG 应用图标与系统设置显示** | 无 `AppIcon.icns` 时 macOS「系统设置 → 隐私与安全性 → 辅助功能 / 蓝牙」与 Finder 仅显示空白占位图标 | `scripts/generate-icon.py` 生成 10 尺寸 Apple HIG 连续圆角 `Resources/AppIcon.icns` 与 `Resources/AppIcon-1024.png`；`scripts/build-app.sh` 自动拷贝入包并写入 `Info.plist` `CFBundleIconFile=AppIcon`；安装至 `/Applications/DjiMic.app` 后刷新 LaunchServices 缓存（`lsregister -f`）彻底修复隐私列表图标显示 |

---

## 3. 单键三手势完整规范（v1.0.0）

全部手势统一收口至 **DJI Mic 2 降噪键（电源键短按）**，不触发红点录制键，确保发射器本机零 WAV 垃圾文件：

| 手势 | 默认动作 | 待机态（Idle）行为 | 说话态（Speaking）行为 | 可选配置项 |
| --- | --- | --- | --- | --- |
| **单击** | **切换说话状态**（奇偶与硬件 NC 彻底解耦） | 聚焦目标应用 → 采集输入框基线文本 → 静音门控并按住右 Option（`0x80040`） → `350ms` 后原子注入「点击前 `0.25s` + 连击窗 + 启动缓冲」预录音频（5ms 淡入）无缝衔接实时流 | 记录停止锚点（`+0.25s` 尾音余量）→ 排空剩余约 `0.5–0.8s` 尾音（最长 `2.2s` 上限，可随时被新点击打断）→ 松开右 Option（`0x0`）并退回低延迟待机缓冲 → 启动 **Smart AX 智能自动回车** | 触发键可选降噪键（推荐）/ 录制键 / 对频键；`高级 ⚙` 可开关「防吞字预录缓冲（默认开）」 |
| **双击** | **切焦点 `Antigravity ↔ Codex`**（`.switchFocus`） | **绝不触碰右 Option**；取消待发回车；直接按 `AppFocusCycle` 在 Antigravity 与 Codex 间切换前景窗口（不移动鼠标指针；切到前台约 `120ms` 后在后台 AX 队列自动确认或将输入光标聚焦到窗口 `AXWebArea` 底部聊天 `AXTextArea`）；若当前锁定了 Antigravity/Codex 则同步更新目标应用，若为「通用」则保持「通用」 | 立即松开右 Option、取消待发回车、置为待机态 → 切换焦点并自动聚焦输入框（绝不卡键、绝不把回车误发到新窗口） | `切焦点 AGY↔Codex`（默认）、`↩ 回车发送`、`⌘↩ Codex排队`、`关闭` |
| **三击** | **删排队 / 撤销**（`.deleteQueuedOrUndo`，第 3 击零尾延迟立即触发） | **绝不触碰右 Option**；通过 `AXUIElement` LIFO 撤回最新一条排队消息（无确认弹窗）；若当前无排队消息或在通用应用中，立即回退发送 **`⌘ + Z`** 撤销输入 | 立即松开右 Option、取消自动回车、置为待机态 → 60ms 后执行删排队或回退 `⌘ + Z` | `删排队 / 撤销`（默认）、`仅撤销 ⌘Z`、`急停 ⌃C/Esc×2`、`清空 ⌘A⌫`、`关闭` |

> **按键节奏提示**：因 Mic 2 状态包每 `250ms` 上报一次（真机实测自然双击间隔约 **`749ms`–`985ms` = 3–4 槽**），过快（`<0.2s`）的鼠标式连击会在同一槽位内翻转抵消；请以约 **`0.5s` 节拍轻按（`哒-哒` / `哒-哒-哒`）**。连击滑动窗口默认 **`1100ms`**（高级中可选 `850ms` / `1100ms` / `1400ms`，旧配置 `550/650/850/950ms` 经 `multiClickSpeedMigratedV3` 自动一次性迁移至 `1100ms`）；若同时关闭双击与三击，单击恢复 `0ms` 零延迟立即触发。

---

## 4. 智能自动回车（Smart AX Text-Arrival Auto-Return）

针对 20s–50s 长语音中豆包云端 ASR 耗时超过固定 `1.2s` 导致空回车的问题，v1.0.0 引入基于 `AXUIElement` 的智能上屏等待机制（`SmartAutoReturnStateMachine`）：

1. **基线采样**：开始说话前异步读取焦点输入框内容（`kAXValueAttribute` / `kAXNumberOfCharactersAttribute` + `kAXStringForRangeParameterizedAttribute`）。
2. **到达与稳定判定**：停讲并经过设定最小延时（`0.8s` / `1.2s` / `1.8s`）后，每 `150ms` 在后台 AX 队列轮询焦点文本，直至检测到**非空且异于基线的新文本**并保持 **`250ms` 不再变化**，立即发送 `Return`。
3. **超时与防误发**：最长等待 **`6.5s`**；若超时后输入框仍为空或无新文本则**跳过回车**不误发；任意窗口切换或人工键鼠操作（`keyDown` / `leftMouseDown` / `rightMouseDown` 计数变更）都会立即取消自动回车。
4. **降级兜底**：对不暴露 AX 文本属性的应用自动回退为定时回车，并对 `>= 18s` 长语音自动补足至少 `2.5s` 缓冲。

---

## 5. Antigravity vs Codex vs 通用快捷键与 AX 按钮对照表

| 能力 | Antigravity Desktop (`com.google.antigravity`) | Codex / ChatGPT Desktop (`com.openai.codex`) | 通用（其他应用） |
| --- | --- | --- | --- |
| **正常发送** | `Return`（本机设为 `WHEN_IDLE` 排队） | `Return`（空闲发送；忙碌时默认 **Steer 插队**） | `Return` |
| **切换排队 / 插队** | 桌面端不支持 `⌘+Return`（`.cmdReturn` 安全回退 `Return`）；注：源码发现未文档化 **`⌥+Return`** 可在 `WHEN_IDLE` 下立即插队或空输入发下一条队列（但与审批确认键冲突，不设为默认） | **`⌘ + Return`**（本机忙碌时切为 **Queue 排队**） | `⌘ + Return` |
| **撤回最新排队消息（三击 AX LIFO）** | 开启 `AXEnhancedUserInterface` + `AXManualAccessibility`，匹配最后一项可用 `AXButton`：<br>• **Path 1（严格祖先守卫）**：仅限 `AXGroup` 为 `"Queued messages"` / `"排队消息"` / `"佇列訊息"` 内，匹配 `"Delete: "` / `"删除："` / `"刪除："`（裸 `"Delete"`/`"删除"` 需同组存在 `"Send now"`/`"立即发送"`/`"Edit"`/`"编辑"` 兄弟按钮）<br>• **Path 2（全局唯一）**：`"Cancel sending message"` / `"取消发送消息"` / `"取消傳送訊息"` | 开启 `AXEnhancedUserInterface`，匹配最后一项可用 `AXButton`：<br>• `"Delete queued message "`（EN）<br>• `"删除队列中第…条消息"`（zh-CN）<br>• `"刪除佇列中的第…則訊息"`（zh-TW）<br>删除后自动入 App Undo 栈（`⌘Z` 可恢复） | 直接回退 **`⌘ + Z`** |
| **撤销输入（三击兜底 / `.undo`）** | `⌘ + Z` | `⌘ + Z` | `⌘ + Z` |
| **急停当前轮（`.smartHardStop`）** | `⌃ + C` | `Esc` × 2（间隔 `250ms`，匹配 2s 确认窗） | `Esc` |
| **清空输入框（`.clearInput`）** | `⌘ + A` → `Delete` | `⌘ + A` → `Delete` | `⌘ + A` → `Delete` |

---

## 6. 明确否决的方案与原因（防回归备忘）

1. **自建 USB-Transport `AudioServerPlugIn` 虚拟麦驱动**：经实证，豆包输入法原生完全兼容 `BlackHole 2ch`（`'virt'` 传输无限制），无声根因是旧 `DoubaoIme` 进程持有 `coreaudiod` 重启前的失效 Mach 端口；无需引入高维护成本的内核/HAL 插件。
2. **使用蓝牙 HFP（16kHz SCO）录音**：DJI Mic 2 HFP 通道不仅采样率低且在 macOS 下常输出 `-120dB` 静音，并会打断 48kHz SPP 音频流；必须全程拦截并绕过。
3. **在 Antigravity Desktop 发送 `⌥ + M` 或在 Codex Desktop 发送 `Tab`**：经反编译核实，`⌥+M` 在 Antigravity 桌面端会**静音语音麦**（仅 CLI 切换队列），`Tab` 仅在 Codex CLI TUI 有效。
4. **全局匹配裸 AX 按钮 `"Delete"` / `"删除"`**：存在误删会话/关闭窗口的高危风险；必须严格限定在 Antigravity `Queued messages / 排队消息` 容器内或使用 Codex 明确排队前缀。
5. **用录音红点键做双击切焦点**：会触发发射器本地 WAV 录制、增加双键记忆负担；已统一收口至单一降噪键的三手势。
6. **用硬件 `nc == true` 直接驱动 UI「说话中」状态**：奇数次三击会翻转硬件 NC 极性但保持待机，必须严格以 `isSpeakingActive` 驱动 UI 与状态机。

---

## 7. 版本里程碑与实机验收归档

- **开源协议**：MIT License（[LICENSE](../LICENSE)）；内置未修改的 Google `liblc3` v1.1.3（Apache License 2.0）。
- **版本演进与实机验收里程碑（2026-12-29）**：
  - **`v0.1`**：脚手架搭建，RFCOMM 10 48kHz LC3 解码 → BlackHole 2ch，降噪键单边触发右 Option，单测 5/5。
  - **`v0.2`**：根治 48kHz 音频管线（23Hz DC 阻塞将直流偏移从 `-46.2dB` 压至 `-84.7dB`、16 帧 PLC、50ms 抖动预缓冲、双向解静音与 48kHz 校准、HFP 先就绪防 `MTU=666` 降级、RunLoop `.common` 单调时钟遥测）、切换默认右 Option 长按说话、豆包失效端口检测、目标应用聚焦、`LocalDev` 持久签名。
  - **`v0.3.0`**：升级为极简 ~320pt 原生 SwiftUI `.transient` `NSPopover`（仅展开时 18Hz 零空载 VU 电平表、条件单行告警、默认折叠 `高级 ⚙` 抽屉、右键快捷菜单）。
  - **`v1.0.0`（Build 10 → 14）**：
    - **Build 10–11**：单键三手势闭环（降噪键单击说话 + 双击 `Antigravity ↔ Codex` 切焦点 + 三击零误点 `AXUIElement` 撤回最新排队消息 / 回退 `⌘Z`）、Smart AX 文本上屏智能自动回车（兼容 Codex ProseMirror 级联 AX 文本提取与严格文本角色门控）、原始 `NC/Rec/Link` 按键边沿日志与完整 `REQUIREMENTS.md` 归档。
    - **Build 12**：按实测 `749ms / 985ms`（3–4 槽）物理节拍校准 `MultiClickSpeed`（`850/1100/1400ms`，默认 `1100ms` + V3 迁移），新增切焦点后自动 AX 聚焦底部聊天 `AXTextArea` 光标 — **实机验收 4/4 次连续双击**（`487ms`、`736ms`、`725ms`、`1000ms`）在 `Antigravity ↔ Codex` 间准确切换并聚焦输入框。
    - **Build 13**：上线零吞字 `3.5s` `PreRollAudioBuffer`（基于 13/13 实测 `DoubaoIme StartIO` `138–317ms` 标定 `350ms` 启动静音门控 + `5ms` 线性淡入）与精确采样时钟尾音排空 — **实机验收 `1.71s` 预录注入 + `0.90s` 尾音排空 + `1.3s ax_stable` 自动回车，开头与结尾零吞字、`0 underruns`**。
    - **Build 14**：集成官方 Apple HIG 连续圆角 `AppIcon.icns`（修复系统设置辅助功能/蓝牙列表无图标问题，Popover 顶部状态卡与 `高级 ⚙` 权限清单全图标化），完成 `/Applications/DjiMic.app` 部署实测（`ax=true, bt=true`, `MTU=667 / 200.0 fps`）与 MIT 开源发布（`motaiyun/DjiMic`）。
