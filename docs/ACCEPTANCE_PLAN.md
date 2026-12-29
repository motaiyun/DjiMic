# DjiMic 分阶段验收门禁（ACCEPTANCE_PLAN）

## Gate-0：协议解析与核心单测（已完成）
- 命令：`swift test`
- 量化标准：
  - 真实抓取的 DJI Mic 2 状态包（待机 `09` / 降噪开 `89` / 内录开 `2a`）CRC-8 100% 校验通过；
  - 任意拆包（37 字节分片）与丢帧截断后自动重同步通过；
  - 状态机首次同步不误触发，降噪开/关状态边沿精确产出 `startSpeaking` / `stopSpeaking`；
  - `liblc3` 解码器产出有限浮点 PCM 并正确执行丢包隐藏（PLC）。

## Gate-1：Release App 构建与签名
- 命令：`./scripts/build-app.sh`
- 量化标准：
  - Release 编译 0 错误；
  - 生成 `build/DjiMic.app`，包含 `LSUIElement=true` 与 `NSBluetoothAlwaysUsageDescription`；
  - `codesign --verify --deep --strict build/DjiMic.app` 返回 0。

## Gate-2：真机端到端闭环验收（DJI Mic 2 + 豆包输入法）
- 条件：蓝牙直连已配对的 DJI Mic 2（如 `DJI-MIC2-xxxxxx`），授予 `DjiMic.app` 蓝牙与辅助功能权限，系统默认输入选 `BlackHole 2ch`。
- 验证项：
  1. 菜单栏显示已连接的 DJI Mic 2（通道 10）且实时电平随说话跳动；
  2. 短按 Mic 2 降噪键 → 豆包输入法自动被右 Option 唤起并清晰转写 48kHz 语音；
  3. 再按降噪键 → 豆包输入法停止收音（可选自动回车生效且键鼠介入可取消）；
  4. 确认 Mic 2 机身存储不新增录音垃圾文件。
