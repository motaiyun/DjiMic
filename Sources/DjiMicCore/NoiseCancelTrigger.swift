import Foundation

/// Which physical button on the DJI transmitter drives dictation and multi-click gestures.
public enum TriggerButton: String, CaseIterable, Codable, Sendable {
    /// DJI Mic 2 Power button short-press (Noise Cancellation toggle: zero local file writes, LED indicates state).
    case noiseCancel = "noise_cancel"
    /// DJI Mic 2 Record button (also triggers internal WAV recording).
    case record = "record"
    /// DJI Mic Mini Pairing/Link button (momentary 0->1->0 pulse).
    case linkPulse = "link_pulse"

    public var label: String {
        switch self {
        case .noiseCancel: return "降噪键（电源键短按 · 推荐）"
        case .record: return "录制键（红点键）"
        case .linkPulse: return "对频键（Mic Mini 兼容）"
        }
    }
}

public enum TriggerEvent: Equatable, Sendable {
    /// Dictation should start (e.g., NC turned ON -> yellow LED).
    case startSpeaking
    /// Dictation should stop (e.g., NC turned OFF -> blue LED).
    case stopSpeaking
    /// Momentary toggle press (for link button pulse).
    case toggleSpeaking
}

/// High-level multi-click gesture output (independent of raw hardware NC parity).
public enum GestureEvent: Equatable, Sendable {
    /// Single click: toggles dictation speaking state (start / stop).
    case singleClick
    /// Double click: send / steer action (or stop + guarded send when speaking).
    case doubleClick
    /// Triple click: undo / hard-stop / clear action (fires immediately on 3rd click).
    case tripleClick
}

/// Sliding inter-click window presets calibrated for DJI Mic 2's 250ms (50-frame) status reporting grid
/// and empirically observed 749ms (3-slot) & 985ms (4-slot) physical double-click intervals.
public enum MultiClickSpeed: Int, CaseIterable, Codable, Sendable {
    case fast = 850
    case normal = 1100
    case relaxed = 1400

    public var shortLabel: String {
        switch self {
        case .fast: return "850ms"
        case .normal: return "1100ms"
        case .relaxed: return "1400ms"
        }
    }

    public var label: String {
        switch self {
        case .fast: return "快（850ms · 紧凑节奏）"
        case .normal: return "标准（1100ms · 推荐）"
        case .relaxed: return "稳（1400ms · 宽松节奏）"
        }
    }
}

/// Concrete synthesized keystroke or Accessibility action resolved from a gesture + `EffectiveAppProfile`.
public enum ResolvedGestureKeystroke: Equatable, Sendable {
    case switchFocus
    case returnKey
    case cmdReturn
    case deleteQueuedOrUndo
    case undo
    case clearInput
    case controlC
    case doubleEscape
    case singleEscape

    public var toastLabel: String {
        switch self {
        case .switchFocus: return "切焦点"
        case .returnKey: return "↩ 发送"
        case .cmdReturn: return "⌘↩ 排队/切换"
        case .deleteQueuedOrUndo: return "删排队/⌘Z"
        case .undo: return "⌘Z 撤销"
        case .clearInput: return "⌘A⌫ 清空"
        case .controlC: return "⌃C 急停"
        case .doubleEscape: return "Esc×2 急停"
        case .singleEscape: return "Esc 取消"
        }
    }
}

/// Action executed when a double-click gesture is detected on the DJI Mic button.
public enum DoubleClickAction: String, CaseIterable, Codable, Sendable {
    case switchFocus = "switch_focus"
    case returnKey = "return_key"
    case cmdReturn = "cmd_return"
    case off = "off"

    public var shortLabel: String {
        switch self {
        case .switchFocus: return "切焦点"
        case .returnKey: return "↩ 回车"
        case .cmdReturn: return "⌘↩ 排队"
        case .off: return "关闭"
        }
    }

    public var compactHint: String {
        switch self {
        case .switchFocus: return "切焦点"
        case .returnKey: return "↩"
        case .cmdReturn: return "⌘↩"
        case .off: return "关"
        }
    }

    /// Resolve the exact action for `profile` based on verified macOS Desktop App bindings:
    /// - `.switchFocus`: toggles foreground focus between Antigravity and Codex.
    /// - `.returnKey`: `Return` across all apps.
    /// - `.cmdReturn`: `⌘+Return` in Codex (Queue/Flip) and Generic; safe `Return` fallback in Antigravity
    ///   (Antigravity Desktop has no `⌘+Return` steer/queue binding; never emits `⌥+M`).
    public func resolve(for profile: EffectiveAppProfile) -> ResolvedGestureKeystroke? {
        switch self {
        case .off:
            return nil
        case .switchFocus:
            return .switchFocus
        case .returnKey:
            return .returnKey
        case .cmdReturn:
            switch profile {
            case .antigravity:
                return .returnKey
            case .codex, .generic:
                return .cmdReturn
            }
        }
    }
}

/// Action executed when a triple-click gesture is detected on the DJI Mic button.
public enum TripleClickAction: String, CaseIterable, Codable, Sendable {
    case deleteQueuedOrUndo = "delete_queued_or_undo"
    case undo = "undo"
    case smartHardStop = "smart_hard_stop"
    case clearInput = "clear_input"
    case off = "off"

    public var shortLabel: String {
        switch self {
        case .deleteQueuedOrUndo: return "删排队 / 撤销"
        case .undo: return "仅撤销 ⌘Z"
        case .smartHardStop: return "急停 ⌃C/Esc×2"
        case .clearInput: return "清空 ⌘A⌫"
        case .off: return "关闭"
        }
    }

    public var compactHint: String {
        switch self {
        case .deleteQueuedOrUndo: return "删排队/撤销"
        case .undo: return "⌘Z"
        case .smartHardStop: return "⌃C/Esc×2"
        case .clearInput: return "⌘A⌫"
        case .off: return "关"
        }
    }

    /// Resolve the exact action for `profile`:
    /// - `.deleteQueuedOrUndo`: AX LIFO delete queued message (with automatic fallback to `⌘+Z`) in Antigravity/Codex; `⌘+Z` in Generic.
    /// - `.undo`: `⌘+Z` across all apps.
    /// - `.smartHardStop`: `⌃+C` in Antigravity, `Esc×2` (250ms apart) in Codex, `Esc` in Generic.
    /// - `.clearInput`: `⌘+A` then `Delete` across all apps.
    public func resolve(for profile: EffectiveAppProfile) -> ResolvedGestureKeystroke? {
        switch self {
        case .off:
            return nil
        case .deleteQueuedOrUndo:
            switch profile {
            case .antigravity, .codex:
                return .deleteQueuedOrUndo
            case .generic:
                return .undo
            }
        case .undo:
            return .undo
        case .clearInput:
            return .clearInput
        case .smartHardStop:
            switch profile {
            case .antigravity:
                return .controlC
            case .codex:
                return .doubleEscape
            case .generic:
                return .singleEscape
            }
        }
    }
}

/// Result returned by `ButtonGestureEngine.consume(_:atMs:)`.
public struct GestureStep: Equatable, Sendable {
    public let events: [GestureEvent]
    public let nextDeadlineMs: Int?

    public init(events: [GestureEvent], nextDeadlineMs: Int?) {
        self.events = events
        self.nextDeadlineMs = nextDeadlineMs
    }
}

/// Pure, deterministic state machine translating DJI telemetry packets into single / double / triple
/// click gestures with sliding inter-click window and zero-tail-wait immediate fire on max click count.
///
/// Design invariants:
/// - First status packet after init/reset initializes baseline silently (never fires on connect/reconnect).
/// - Every physical NC/Rec toggle edge (both ON and OFF) counts as one physical click, decoupling
///   dictation state from hardware NC parity so odd triple-clicks never desynchronize speaking state.
/// - `debounceMs = 70` (< 92ms minimum BT burst spacing) avoids swallowing valid rapid clicks.
/// - Sliding window (`multiClickWindowMs`, default `1100ms`) accommodates Mic 2's 250ms status packet grid (2–4 slots).
/// - Zero-latency immediate `.singleClick` when both `doubleClickEnabled` and `tripleClickEnabled` are false.
public struct ButtonGestureEngine: Sendable {
    public var button: TriggerButton
    public var debounceMs: Int
    public var multiClickWindowMs: Int
    public var doubleClickEnabled: Bool
    public var tripleClickEnabled: Bool

    private var initialized = false
    private var lastNoiseCancel = false
    private var lastRecording = false
    private var lastLinkPressed = false
    private var lastAcceptedClickMs: Int = -10_000

    public private(set) var pendingClicks: Int = 0
    public private(set) var deadlineMs: Int?

    public init(
        button: TriggerButton = .noiseCancel,
        debounceMs: Int = 70,
        multiClickWindowMs: Int = MultiClickSpeed.normal.rawValue,
        doubleClickEnabled: Bool = true,
        tripleClickEnabled: Bool = true
    ) {
        self.button = button
        self.debounceMs = debounceMs
        self.multiClickWindowMs = multiClickWindowMs
        self.doubleClickEnabled = doubleClickEnabled
        self.tripleClickEnabled = tripleClickEnabled
    }

    public mutating func reset() {
        initialized = false
        lastNoiseCancel = false
        lastRecording = false
        lastLinkPressed = false
        lastAcceptedClickMs = -10_000
        pendingClicks = 0
        deadlineMs = nil
    }

    /// Clear any pending multi-click accumulation without losing the synced hardware baseline.
    public mutating func cancelPending() {
        pendingClicks = 0
        deadlineMs = nil
    }

    /// Feed a validated status report with a monotonic millisecond timestamp.
    public mutating func consume(_ status: DjiStatusReport, atMs nowMs: Int) -> GestureStep {
        let nc = status.noiseCancelEnabled
        let rec = status.recordingEnabled
        let link = status.linkButtonPressed

        if !initialized {
            initialized = true
            lastNoiseCancel = nc
            lastRecording = rec
            lastLinkPressed = link
            return GestureStep(events: [], nextDeadlineMs: nil)
        }

        let prevNC = lastNoiseCancel
        let prevRec = lastRecording
        let prevLink = lastLinkPressed

        lastNoiseCancel = nc
        lastRecording = rec
        lastLinkPressed = link

        let clicked: Bool
        switch button {
        case .noiseCancel:
            clicked = (nc != prevNC)
        case .record:
            clicked = (rec != prevRec)
        case .linkPulse:
            clicked = (link && !prevLink)
        }

        var events: [GestureEvent] = []

        // Flush expired pending clicks first if deadline has already elapsed
        if pendingClicks > 0, let dl = deadlineMs, nowMs > dl {
            events.append(pendingClicks == 1 ? .singleClick : .doubleClick)
            pendingClicks = 0
            deadlineMs = nil
        }

        guard clicked else {
            if pendingClicks > 0, let dl = deadlineMs, nowMs >= dl {
                events.append(pendingClicks == 1 ? .singleClick : .doubleClick)
                pendingClicks = 0
                deadlineMs = nil
            }
            return GestureStep(events: events, nextDeadlineMs: deadlineMs)
        }

        // Hardware bounce guard
        guard nowMs - lastAcceptedClickMs >= debounceMs else {
            return GestureStep(events: events, nextDeadlineMs: deadlineMs)
        }
        lastAcceptedClickMs = nowMs

        // Fast path: neither double-click nor triple-click enabled -> 0ms immediate single-click
        if (!doubleClickEnabled && !tripleClickEnabled) || multiClickWindowMs <= 0 {
            events.append(.singleClick)
            pendingClicks = 0
            deadlineMs = nil
            return GestureStep(events: events, nextDeadlineMs: nil)
        }

        // Double-click only (triple-click disabled): fire immediately on 2nd click
        if doubleClickEnabled && !tripleClickEnabled {
            if pendingClicks == 0 {
                pendingClicks = 1
                deadlineMs = nowMs + multiClickWindowMs
            } else {
                events.append(.doubleClick)
                pendingClicks = 0
                deadlineMs = nil
            }
            return GestureStep(events: events, nextDeadlineMs: deadlineMs)
        }

        // Triple-click enabled (with or without double-click): sliding window, fire immediately on 3rd click
        switch pendingClicks {
        case 0:
            pendingClicks = 1
            deadlineMs = nowMs + multiClickWindowMs
        case 1:
            pendingClicks = 2
            deadlineMs = nowMs + multiClickWindowMs
        default:
            events.append(.tripleClick)
            pendingClicks = 0
            deadlineMs = nil
        }

        return GestureStep(events: events, nextDeadlineMs: deadlineMs)
    }

    /// Flush any pending gesture whose deadline has been reached (called from RunLoop.common timer).
    public mutating func flush(atMs nowMs: Int) -> GestureEvent? {
        guard pendingClicks > 0, let dl = deadlineMs, nowMs >= dl else {
            return nil
        }
        let count = pendingClicks
        pendingClicks = 0
        deadlineMs = nil
        return count == 1 ? .singleClick : .doubleClick
    }
}

/// Legacy single-edge state machine retained for backward compatibility.
public struct ButtonTriggerEngine: Sendable {
    public var button: TriggerButton
    public var debounceMs: Int

    private var initialized = false
    private var lastNoiseCancel = false
    private var lastRecording = false
    private var lastLinkPressed = false
    private var lastTriggerMs: Int = -10_000

    public init(button: TriggerButton = .noiseCancel, debounceMs: Int = 150) {
        self.button = button
        self.debounceMs = debounceMs
    }

    public mutating func reset() {
        initialized = false
        lastNoiseCancel = false
        lastRecording = false
        lastLinkPressed = false
        lastTriggerMs = -10_000
    }

    /// Feed a validated status report with a monotonic millisecond timestamp.
    /// The first status after connect/reset initializes baseline state without firing any trigger.
    public mutating func consume(_ status: DjiStatusReport, atMs nowMs: Int) -> TriggerEvent? {
        let nc = status.noiseCancelEnabled
        let rec = status.recordingEnabled
        let link = status.linkButtonPressed

        if !initialized {
            initialized = true
            lastNoiseCancel = nc
            lastRecording = rec
            lastLinkPressed = link
            return nil
        }

        let prevNC = lastNoiseCancel
        let prevRec = lastRecording
        let prevLink = lastLinkPressed

        lastNoiseCancel = nc
        lastRecording = rec
        lastLinkPressed = link

        guard nowMs - lastTriggerMs >= debounceMs else {
            return nil
        }

        switch button {
        case .noiseCancel:
            guard nc != prevNC else { return nil }
            lastTriggerMs = nowMs
            return nc ? .startSpeaking : .stopSpeaking

        case .record:
            guard rec != prevRec else { return nil }
            lastTriggerMs = nowMs
            return rec ? .startSpeaking : .stopSpeaking

        case .linkPulse:
            // Trigger on rising edge (0 -> 1)
            guard link && !prevLink else { return nil }
            lastTriggerMs = nowMs
            return .toggleSpeaking
        }
    }
}
