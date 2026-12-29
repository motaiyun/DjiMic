import AppKit
import ApplicationServices
import Carbon
import DjiMicCore
import Foundation

/// How DjiMic triggers the host voice input shortcut (tuned for DoubaoIme Right Option / Alt).
enum HotkeyMode: String, CaseIterable {
    case rightOptionHold = "right_option_hold"
    case rightOptionTap = "right_option_tap"
    case rightOptionDoubleTap = "right_option_double_tap"
    case fnTap = "fn_tap"
    case optionSpace = "option_space"
    case controlSpace = "control_space"
    case none = "none"

    var label: String {
        switch self {
        case .rightOptionHold: return "右 Option / Alt（长按说话 · 降噪开按住/关松开 · 豆包默认）"
        case .rightOptionTap: return "右 Option / Alt（单击开关 · 需豆包开启单击模式）"
        case .rightOptionDoubleTap: return "右 Option / Alt（双击开自由说 · 单击停）"
        case .fnTap: return "fn（单击开关）"
        case .optionSpace: return "⌥ Space"
        case .controlSpace: return "⌃ Space"
        case .none: return "仅 48kHz 麦克风（不发快捷键）"
        }
    }

    var shortLabel: String {
        switch self {
        case .rightOptionHold: return "右 Option 长按说话（豆包默认）"
        case .rightOptionTap: return "右 Option 单击开关"
        case .rightOptionDoubleTap: return "右 Option 双击自由说"
        case .fnTap: return "fn 单击开关"
        case .optionSpace: return "⌥ Space"
        case .controlSpace: return "⌃ Space"
        case .none: return "仅麦克风（不发键）"
        }
    }
}

enum AutoReturnDelay: Double, CaseIterable {
    case off = 0
    case fast = 0.8
    case normal = 1.2
    case relaxed = 1.8

    var label: String {
        switch self {
        case .off: return "关闭（先看字再手动回车）"
        case .fast: return "停讲后 0.8 秒自动回车"
        case .normal: return "停讲后 1.2 秒自动回车（默认）"
        case .relaxed: return "停讲后 1.8 秒自动回车"
        }
    }

    var shortLabel: String {
        switch self {
        case .off: return "关"
        case .fast: return "0.8s"
        case .normal: return "1.2s"
        case .relaxed: return "1.8s"
        }
    }
}

/// Synthesizes precise macOS CGEvents for Right Option (kVK_RightOption + NX_DEVICERALTKEYMASK = 0x00080040),
/// app-aware multi-click gestures (Return, ⌘↩, ⌘Z, ⌘A⌫, ⌃C, Esc×2), and guarded post-dictation actions.
/// All delayed key sequences run on main queue and are cancellable.
final class HotkeySender {
    static let syntheticTag: Int64 = 0x444A_494D // "DJIM"
    /// Hardware modifier mask distinguishing Right Option from Left Option on macOS (`NX_DEVICERALTKEYMASK`).
    /// Verified against DoubaoIme `OimeCommon.ASRShortcutModifierFlags` (`0x0008_0040`).
    private static let rightAltDeviceMask: UInt64 = 0x0000_0040
    private static let rightOptionDownFlags = CGEventFlags(
        rawValue: CGEventFlags.maskAlternate.rawValue | rightAltDeviceMask
    )

    private var isHoldingRightOption = false
    private var holdWatchdog: DispatchWorkItem?
    private var pendingReturnWork: DispatchWorkItem?
    private var pendingReturnSnapshotWork: DispatchWorkItem?
    private var smartReturnTimer: Timer?
    private var smartReturnGeneration: UInt64 = 0
    private var scheduledKeyItems: [DispatchWorkItem] = []

    static var isAccessibilityTrusted: Bool {
        AXIsProcessTrusted()
    }

    static func requestAccessibilityPrompt() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    /// Prompt Accessibility trust AND open macOS System Settings directly to Privacy & Security -> Accessibility.
    static func openAccessibilitySettings() {
        requestAccessibilityPrompt()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
            Log.write("已打开系统设置 → 隐私与安全性 → 辅助功能")
        }
    }

    func handleStartSpeaking(mode: HotkeyMode) {
        cancelPendingReturn()
        cancelScheduledKeys()
        guard mode != .none else { return }
        guard Self.isAccessibilityTrusted else {
            Log.write("辅助功能未授权 (ax=false)，无法发送开始快捷键（\(mode.rawValue)）")
            return
        }

        switch mode {
        case .rightOptionHold:
            beginRightOptionHold()
        case .rightOptionTap:
            sendRightOptionTap()
        case .rightOptionDoubleTap:
            sendRightOptionDoubleTap()
        case .fnTap:
            sendFnTap()
        case .optionSpace:
            sendKeyCombo(keyCode: CGKeyCode(kVK_Space), flags: .maskAlternate)
        case .controlSpace:
            sendKeyCombo(keyCode: CGKeyCode(kVK_Space), flags: .maskControl)
        case .none:
            break
        }
    }

    func handleStopSpeaking(
        mode: HotkeyMode,
        autoReturn: AutoReturnDelay,
        expectedFrontmostPID: pid_t? = nil,
        speechDurationSec: TimeInterval = 0,
        baselineTextSnapshot: String? = nil
    ) {
        cancelScheduledKeys()
        guard mode != .none else { return }
        guard Self.isAccessibilityTrusted else {
            Log.write("辅助功能未授权 (ax=false)，无法发送停止快捷键（\(mode.rawValue)）")
            return
        }

        switch mode {
        case .rightOptionHold:
            endRightOptionHold()
        case .rightOptionTap:
            sendRightOptionTap()
        case .rightOptionDoubleTap:
            sendRightOptionTap()
        case .fnTap:
            sendFnTap()
        case .optionSpace:
            sendKeyCombo(keyCode: CGKeyCode(kVK_Space), flags: .maskAlternate)
        case .controlSpace:
            sendKeyCombo(keyCode: CGKeyCode(kVK_Space), flags: .maskControl)
        case .none:
            break
        }

        if autoReturn != .off {
            scheduleSmartAutoReturn(
                delay: autoReturn.rawValue,
                expectedFrontmostPID: expectedFrontmostPID,
                speechDurationSec: speechDurationSec,
                baselineTextSnapshot: baselineTextSnapshot
            )
        }
    }

    func handleToggleSpeaking(mode: HotkeyMode) {
        cancelPendingReturn()
        cancelScheduledKeys()
        guard mode != .none else { return }
        guard Self.isAccessibilityTrusted else {
            Log.write("辅助功能未授权 (ax=false)，无法发送切换快捷键（\(mode.rawValue)）")
            return
        }

        switch mode {
        case .rightOptionHold:
            if isHoldingRightOption { endRightOptionHold() } else { beginRightOptionHold() }
        case .rightOptionTap:
            sendRightOptionTap()
        case .rightOptionDoubleTap:
            sendRightOptionDoubleTap()
        case .fnTap:
            sendFnTap()
        case .optionSpace:
            sendKeyCombo(keyCode: CGKeyCode(kVK_Space), flags: .maskAlternate)
        case .controlSpace:
            sendKeyCombo(keyCode: CGKeyCode(kVK_Space), flags: .maskControl)
        case .none:
            break
        }
    }

    // MARK: - Multi-Click Gesture Keystrokes

    func executeGestureKeystroke(_ keystroke: ResolvedGestureKeystroke, context: String) {
        guard Self.isAccessibilityTrusted else {
            Log.write("辅助功能未授权 (ax=false)，无法执行手势动作（\(context): \(keystroke.toastLabel)）")
            return
        }
        Log.write("执行手势动作 [\(context)] → \(keystroke.toastLabel)")
        switch keystroke {
        case .switchFocus:
            break
        case .returnKey:
            sendReturn()
        case .cmdReturn:
            sendCmdReturn()
        case .deleteQueuedOrUndo, .undo:
            sendUndo()
        case .clearInput:
            sendClearInput()
        case .controlC:
            sendHardStop(profile: .antigravity)
        case .doubleEscape:
            sendHardStop(profile: .codex)
        case .singleEscape:
            sendHardStop(profile: .generic)
        }
    }

    func sendReturn() {
        guard Self.isAccessibilityTrusted else {
            Log.write("辅助功能未授权 (ax=false)，无法发送 Return")
            return
        }
        postSimpleKey(keyCode: CGKeyCode(kVK_Return), flags: [], logLabel: "Return")
    }

    func sendCmdReturn() {
        guard Self.isAccessibilityTrusted else {
            Log.write("辅助功能未授权 (ax=false)，无法发送 ⌘+Return")
            return
        }
        postSimpleKey(keyCode: CGKeyCode(kVK_Return), flags: .maskCommand, logLabel: "⌘+Return")
    }

    func sendUndo() {
        guard Self.isAccessibilityTrusted else {
            Log.write("辅助功能未授权 (ax=false)，无法发送 ⌘+Z")
            return
        }
        postSimpleKey(keyCode: CGKeyCode(kVK_ANSI_Z), flags: .maskCommand, logLabel: "⌘+Z (Undo)")
    }

    func sendClearInput() {
        guard Self.isAccessibilityTrusted else {
            Log.write("辅助功能未授权 (ax=false)，无法发送 ⌘+A Delete")
            return
        }
        postSimpleKey(keyCode: CGKeyCode(kVK_ANSI_A), flags: .maskCommand, logLabel: "⌘+A (Select All)")
        scheduleKeyStep(after: 0.045) { [weak self] in
            self?.postSimpleKey(keyCode: CGKeyCode(kVK_Delete), flags: [], logLabel: "Delete (Clear)")
        }
    }

    func sendHardStop(profile: EffectiveAppProfile) {
        guard Self.isAccessibilityTrusted else {
            Log.write("辅助功能未授权 (ax=false)，无法发送急停快捷键（\(profile.displayName)）")
            return
        }
        switch profile {
        case .antigravity:
            postSimpleKey(keyCode: CGKeyCode(kVK_ANSI_C), flags: .maskControl, logLabel: "⌃+C (Antigravity Hard Stop)")
        case .codex:
            postSimpleKey(keyCode: CGKeyCode(kVK_Escape), flags: [], logLabel: "Esc #1 (Codex Hard Stop)")
            scheduleKeyStep(after: 0.25) { [weak self] in
                self?.postSimpleKey(keyCode: CGKeyCode(kVK_Escape), flags: [], logLabel: "Esc #2 (Codex Hard Stop)")
            }
        case .generic:
            postSimpleKey(keyCode: CGKeyCode(kVK_Escape), flags: [], logLabel: "Esc (Generic Cancel)")
        }
    }

    /// Schedule a cancellable short follow-up step on main (e.g., running triple-click right after RightOption Up).
    func scheduleFollowUp(after delay: TimeInterval, _ block: @escaping () -> Void) {
        scheduleKeyStep(after: delay, block)
    }

    /// Schedule a post-dictation action (auto-return or double-click guarded send) that automatically cancels
    /// if the user switches windows or touches the keyboard/mouse during the settle delay.
    func scheduleGuardedAction(
        delay: TimeInterval,
        expectedFrontmostPID: pid_t?,
        label: String,
        action: @escaping () -> Void
    ) {
        cancelPendingReturn()
        // Wait 80ms before snapshotting HID event counters so synthetic stop keyDown (e.g. Option+Space)
        // has already been counted by WindowServer and does not falsely self-cancel the guarded action.
        let settleDelay: TimeInterval = min(0.08, delay * 0.5)
        let remainingDelay: TimeInterval = max(0.05, delay - settleDelay)
        let pinnedPID = expectedFrontmostPID ?? NSWorkspace.shared.frontmostApplication?.processIdentifier

        let snapshotWork = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingReturnSnapshotWork = nil
            let initialKeyCount = CGEventSource.counterForEventType(.hidSystemState, eventType: .keyDown)
            let initialLeftClickCount = CGEventSource.counterForEventType(.hidSystemState, eventType: .leftMouseDown)
            let initialRightClickCount = CGEventSource.counterForEventType(.hidSystemState, eventType: .rightMouseDown)

            let fireWork = DispatchWorkItem { [weak self] in
                self?.pendingReturnWork = nil
                let currentPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
                let currentKeyCount = CGEventSource.counterForEventType(.hidSystemState, eventType: .keyDown)
                let currentLeftClickCount = CGEventSource.counterForEventType(.hidSystemState, eventType: .leftMouseDown)
                let currentRightClickCount = CGEventSource.counterForEventType(.hidSystemState, eventType: .rightMouseDown)

                guard currentPID == pinnedPID,
                      currentKeyCount == initialKeyCount,
                      currentLeftClickCount == initialLeftClickCount,
                      currentRightClickCount == initialRightClickCount else {
                    Log.write("检测到窗口切换或键鼠操作，已自动取消待发送的\(label)")
                    return
                }
                action()
            }
            self.pendingReturnWork = fireWork
            DispatchQueue.main.asyncAfter(deadline: .now() + remainingDelay, execute: fireWork)
        }

        pendingReturnSnapshotWork = snapshotWork
        DispatchQueue.main.asyncAfter(deadline: .now() + settleDelay, execute: snapshotWork)
    }

    /// Release any held modifier and cancel queued taps/returns immediately so keys never stick.
    func releaseAllSafety() {
        cancelPendingReturn()
        cancelScheduledKeys()
        if isHoldingRightOption {
            endRightOptionHold()
        }
    }

    /// Smart AX Text-Arrival Auto-Return:
    /// Waits for `delay` (0.8s/1.2s/1.8s), then checks the focused element via Accessibility every 150ms
    /// up to 6.5s so long utterances (e.g. 20s-50s) never send Return before DoubaoIme finishes cloud ASR.
    /// Automatically cancels if the user switches windows or touches the keyboard/mouse.
    func scheduleSmartAutoReturn(
        delay: TimeInterval,
        expectedFrontmostPID: pid_t?,
        speechDurationSec: TimeInterval,
        baselineTextSnapshot: String?
    ) {
        cancelPendingReturn()
        smartReturnGeneration &+= 1
        let gen = smartReturnGeneration
        let stopNs = DispatchTime.now().uptimeNanoseconds
        let settleDelay: TimeInterval = min(0.08, delay * 0.5)
        let pinnedPID = expectedFrontmostPID ?? NSWorkspace.shared.frontmostApplication?.processIdentifier
        let minDelayMs = Int((delay * 1000.0).rounded())
        let speechDurationMs = Int((max(0, speechDurationSec) * 1000.0).rounded())

        let snapshotWork = DispatchWorkItem { [weak self] in
            guard let self, self.smartReturnGeneration == gen else { return }
            self.pendingReturnSnapshotWork = nil

            let initialKeyCount = CGEventSource.counterForEventType(.hidSystemState, eventType: .keyDown)
            let initialLeftClickCount = CGEventSource.counterForEventType(.hidSystemState, eventType: .leftMouseDown)
            let initialRightClickCount = CGEventSource.counterForEventType(.hidSystemState, eventType: .rightMouseDown)

            var stateMachine = SmartAutoReturnStateMachine(
                minDelayMs: minDelayMs,
                maxWaitMs: 6_500,
                stabilityMs: 250,
                speechDurationMs: speechDurationMs,
                baselineText: baselineTextSnapshot
            )
            var axReadInFlight = false

            let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
                guard let self, self.smartReturnGeneration == gen else { return }

                let currentPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
                let currentKeyCount = CGEventSource.counterForEventType(.hidSystemState, eventType: .keyDown)
                let currentLeftClickCount = CGEventSource.counterForEventType(.hidSystemState, eventType: .leftMouseDown)
                let currentRightClickCount = CGEventSource.counterForEventType(.hidSystemState, eventType: .rightMouseDown)

                guard currentPID == pinnedPID,
                      currentKeyCount == initialKeyCount,
                      currentLeftClickCount == initialLeftClickCount,
                      currentRightClickCount == initialRightClickCount else {
                    Log.write("检测到窗口切换或键鼠操作，已自动取消待发送的自动回车")
                    self.cancelPendingReturn()
                    return
                }

                guard !axReadInFlight else { return }
                axReadInFlight = true
                let targetPID = currentPID ?? -1

                QueuedMessageCanceller.probeFocusedTextAsync(pid: targetPID) { [weak self] probe in
                    axReadInFlight = false
                    guard let self, self.smartReturnGeneration == gen else { return }

                    // Re-check HID/window guards after async AX IPC before firing Return
                    let postPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
                    let postKeyCount = CGEventSource.counterForEventType(.hidSystemState, eventType: .keyDown)
                    let postLeftClickCount = CGEventSource.counterForEventType(.hidSystemState, eventType: .leftMouseDown)
                    let postRightClickCount = CGEventSource.counterForEventType(.hidSystemState, eventType: .rightMouseDown)
                    guard postPID == pinnedPID,
                          postKeyCount == initialKeyCount,
                          postLeftClickCount == initialLeftClickCount,
                          postRightClickCount == initialRightClickCount else {
                        Log.write("检测到窗口切换或键鼠操作，已自动取消待发送的自动回车")
                        self.cancelPendingReturn()
                        return
                    }

                    let elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - stopNs) / 1_000_000)
                    let roleTag = probe.role ?? "nil"
                    let subroleTag = probe.subrole ?? "-"
                    switch stateMachine.evaluate(elapsedMs: elapsedMs, currentAXText: probe.text) {
                    case .wait:
                        break
                    case .fireReturn(let reason):
                        self.cancelPendingReturn()
                        self.sendReturn()
                        Log.write(String(
                            format: "自动回车已发送（Return, %@, role=%@(%@), src=%@, 等候上屏 %.1fs, 说话 %.1fs, pid=%d）",
                            reason, roleTag, subroleTag, probe.source, Double(elapsedMs) / 1000.0, speechDurationSec, targetPID
                        ))
                    case .skipTimeout:
                        self.cancelPendingReturn()
                        Log.write(String(
                            format: "等待上屏超时 6.5s，输入框仍无新文本，已跳过自动回车（role=%@(%@), src=%@, 说话 %.1fs, pid=%d）",
                            roleTag, subroleTag, probe.source, speechDurationSec, targetPID
                        ))
                    }
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.smartReturnTimer = timer
        }

        pendingReturnSnapshotWork = snapshotWork
        DispatchQueue.main.asyncAfter(deadline: .now() + settleDelay, execute: snapshotWork)
    }

    func cancelPendingReturn() {
        smartReturnGeneration &+= 1
        smartReturnTimer?.invalidate()
        smartReturnTimer = nil
        pendingReturnSnapshotWork?.cancel()
        pendingReturnSnapshotWork = nil
        pendingReturnWork?.cancel()
        pendingReturnWork = nil
    }

    private func cancelScheduledKeys() {
        for item in scheduledKeyItems {
            item.cancel()
        }
        scheduledKeyItems.removeAll(keepingCapacity: true)
    }

    private func scheduleKeyStep(after delay: TimeInterval, _ block: @escaping () -> Void) {
        var itemRef: DispatchWorkItem?
        let item = DispatchWorkItem { [weak self] in
            if let self, let ref = itemRef {
                self.scheduledKeyItems.removeAll { $0 === ref }
            }
            block()
        }
        itemRef = item
        scheduledKeyItems.append(item)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    // MARK: - Low-level CGEvent synthesis

    private func postSimpleKey(keyCode: CGKeyCode, flags: CGEventFlags, logLabel: String) {
        let src = CGEventSource(stateID: .hidSystemState)
        guard let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false) else {
            return
        }
        if !flags.isEmpty {
            down.flags = flags
            up.flags = flags
        }
        down.setIntegerValueField(.eventSourceUserData, value: Self.syntheticTag)
        up.setIntegerValueField(.eventSourceUserData, value: Self.syntheticTag)
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
        Log.write("已发送按键：\(logLabel) (keyCode=\(keyCode), pid=\(pid))")
    }

    private func postRightOption(down: Bool) {
        let src = CGEventSource(stateID: .hidSystemState)
        guard let ev = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(kVK_RightOption), keyDown: down) else {
            return
        }
        ev.type = .flagsChanged
        let flags: CGEventFlags = down ? Self.rightOptionDownFlags : []
        ev.flags = flags
        ev.setIntegerValueField(.eventSourceUserData, value: Self.syntheticTag)
        ev.post(tap: .cghidEventTap)
    }

    private func sendRightOptionTap() {
        postRightOption(down: true)
        scheduleKeyStep(after: 0.035) { [weak self] in
            self?.postRightOption(down: false)
            Log.write("已发送快捷键：右 Option 单击 (keyCode=61, flags=0x80040→0x0)")
        }
    }

    private func sendRightOptionDoubleTap() {
        postRightOption(down: true)
        scheduleKeyStep(after: 0.035) { [weak self] in
            self?.postRightOption(down: false)
            self?.scheduleKeyStep(after: 0.11) { [weak self] in
                self?.postRightOption(down: true)
                self?.scheduleKeyStep(after: 0.035) { [weak self] in
                    self?.postRightOption(down: false)
                    Log.write("已发送快捷键：右 Option 双击 (keyCode=61, flags=0x80040)")
                }
            }
        }
    }

    private func beginRightOptionHold() {
        holdWatchdog?.cancel()
        isHoldingRightOption = true
        postRightOption(down: true)
        Log.write("已按住快捷键：右 Option Down (keyCode=61, flags=0x80040, 长按说话)")

        // Safety watchdog: never leave Option stuck beyond 120 seconds
        let wd = DispatchWorkItem { [weak self] in
            guard let self, self.isHoldingRightOption else { return }
            Log.write("右 Option 长按超时 120 秒，自动释放防卡键")
            self.endRightOptionHold()
        }
        holdWatchdog = wd
        DispatchQueue.main.asyncAfter(deadline: .now() + 120.0, execute: wd)
    }

    private func endRightOptionHold() {
        holdWatchdog?.cancel()
        holdWatchdog = nil
        isHoldingRightOption = false
        postRightOption(down: false)
        Log.write("已松开快捷键：右 Option Up (keyCode=61, flags=0x0, 结束说话)")
    }

    private func sendFnTap() {
        let srcDown = CGEventSource(stateID: .hidSystemState)
        if let down = CGEvent(keyboardEventSource: srcDown, virtualKey: CGKeyCode(kVK_Function), keyDown: true) {
            down.type = .flagsChanged
            down.flags = .maskSecondaryFn
            down.setIntegerValueField(.eventSourceUserData, value: Self.syntheticTag)
            down.post(tap: .cghidEventTap)
        }
        scheduleKeyStep(after: 0.03) {
            let srcUp = CGEventSource(stateID: .hidSystemState)
            if let up = CGEvent(keyboardEventSource: srcUp, virtualKey: CGKeyCode(kVK_Function), keyDown: false) {
                up.type = .flagsChanged
                up.flags = []
                up.setIntegerValueField(.eventSourceUserData, value: Self.syntheticTag)
                up.post(tap: .cghidEventTap)
            }
            Log.write("已发送快捷键：fn 单击 (keyCode=63)")
        }
    }

    private func sendKeyCombo(keyCode: CGKeyCode, flags: CGEventFlags) {
        let src = CGEventSource(stateID: .hidSystemState)
        if let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true) {
            down.flags = flags
            down.setIntegerValueField(.eventSourceUserData, value: Self.syntheticTag)
            down.post(tap: .cghidEventTap)
        }
        scheduleKeyStep(after: 0.045) {
            let srcUp = CGEventSource(stateID: .hidSystemState)
            if let up = CGEvent(keyboardEventSource: srcUp, virtualKey: keyCode, keyDown: false) {
                up.flags = flags
                up.setIntegerValueField(.eventSourceUserData, value: Self.syntheticTag)
                up.post(tap: .cghidEventTap)
            }
            Log.write(String(format: "已发送组合键：keyCode=%u flags=0x%llx", keyCode, flags.rawValue))
        }
    }
}
