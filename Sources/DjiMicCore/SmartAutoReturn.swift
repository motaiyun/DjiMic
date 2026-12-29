import Foundation

/// Outcome produced by `SmartAutoReturnStateMachine.evaluate(elapsedMs:currentAXText:)`.
public enum SmartAutoReturnOutcome: Equatable, Sendable {
    case wait
    case fireReturn(reason: String)
    case skipTimeout
}

/// Pure, deterministic state machine for Smart AX Text-Arrival Auto-Return.
///
/// Prevents fixed-delay auto-return (e.g. 1.2s) from firing Return BEFORE DoubaoIme finishes
/// cloud ASR on long utterances (20s-50s):
/// - When Accessibility focused text is readable: waits until non-empty new text (differing from
///   `baselineText` captured at `startSpeaking`) arrives AND stays unchanged for `stabilityMs` (250ms)
///   once `minDelayMs` has elapsed; polls up to `maxWaitMs` (6.5s). If `maxWaitMs` expires with
///   still-empty / unchanged text, skips firing a stray Return cleanly.
/// - When Accessibility text is unreadable (`currentAXText == nil`): falls back to `minDelayMs`,
///   extending to at least 2.5s for long utterances (`speechDurationMs >= 18_000`).
public struct SmartAutoReturnStateMachine: Sendable {
    public let minDelayMs: Int
    public let maxWaitMs: Int
    public let stabilityMs: Int
    public let speechDurationMs: Int
    public let baselineTrimmed: String

    private var lastObservedNewText: String?
    private var stableSinceMs: Int?

    public init(
        minDelayMs: Int,
        maxWaitMs: Int = 6_500,
        stabilityMs: Int = 250,
        speechDurationMs: Int = 0,
        baselineText: String? = nil
    ) {
        self.minDelayMs = max(0, minDelayMs)
        self.maxWaitMs = max(self.minDelayMs, maxWaitMs)
        self.stabilityMs = max(0, stabilityMs)
        self.speechDurationMs = max(0, speechDurationMs)
        self.baselineTrimmed = (baselineText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public mutating func evaluate(elapsedMs: Int, currentAXText: String?) -> SmartAutoReturnOutcome {
        // Fallback when focused app does not expose AX text attributes
        guard let rawText = currentAXText else {
            let fallbackDelayMs = (speechDurationMs >= 18_000) ? max(minDelayMs, 2_500) : minDelayMs
            if elapsedMs >= fallbackDelayMs {
                return .fireReturn(reason: "ax_fallback")
            }
            return .wait
        }

        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasNewNonEmptyText = !trimmed.isEmpty && (trimmed != baselineTrimmed)

        if hasNewNonEmptyText {
            if lastObservedNewText != trimmed {
                lastObservedNewText = trimmed
                stableSinceMs = elapsedMs
            }
            if elapsedMs >= minDelayMs,
               let stableStart = stableSinceMs,
               (elapsedMs - stableStart) >= stabilityMs {
                return .fireReturn(reason: "ax_stable")
            }
            if elapsedMs >= maxWaitMs {
                return .fireReturn(reason: "ax_max_wait_text")
            }
            return .wait
        } else {
            lastObservedNewText = nil
            stableSinceMs = nil
            if elapsedMs >= maxWaitMs {
                return .skipTimeout
            }
            return .wait
        }
    }
}

/// Diagnostic snapshot returned by focused-element Accessibility text probing.
public struct AXTextProbeResult: Equatable, Sendable {
    public let text: String?
    public let role: String?
    public let subrole: String?
    public let source: String

    public init(text: String?, role: String?, subrole: String? = nil, source: String) {
        self.text = text
        self.role = role
        self.subrole = subrole
        self.source = source
    }
}

/// Pure, unit-testable Accessibility text extraction rules for Chromium/Electron/ProseMirror/native composers.
/// Prevents two failure modes observed on Codex Desktop (Chromium 159 + ProseMirror):
/// 1. Returning `""` on non-text elements (`AXWebArea` / container `AXGroup`), which falsely blocks `ax_fallback`.
/// 2. Short-circuiting on `AXValue == ""` on multi-node `contenteditable` editors whose actual text lives in
///    `AXStringForRange` or child `AXStaticText` nodes.
public enum AXTextExtraction {
    public static let primaryTextRoles: Set<String> = [
        "AXTextArea",
        "AXTextField",
        "AXComboBox",
        "AXSearchField",
    ]

    public static func isReadableTextRole(
        role: String?,
        hasNumberOfCharacters: Bool,
        hasSelectedTextRange: Bool,
        hasEditableAncestor: Bool
    ) -> Bool {
        guard let role else { return false }
        if primaryTextRoles.contains(role) {
            return true
        }
        if role == "AXGroup" && (hasNumberOfCharacters || hasSelectedTextRange || hasEditableAncestor) {
            return true
        }
        return false
    }

    public static func resolve(
        role: String?,
        subrole: String? = nil,
        axValue: String?,
        placeholderValue: String?,
        numberOfCharacters: Int?,
        stringForRange: String?,
        childStaticTexts: [String],
        hasSelectedTextRange: Bool,
        hasEditableAncestor: Bool
    ) -> AXTextProbeResult {
        guard isReadableTextRole(
            role: role,
            hasNumberOfCharacters: numberOfCharacters != nil,
            hasSelectedTextRange: hasSelectedTextRange,
            hasEditableAncestor: hasEditableAncestor
        ) else {
            return AXTextProbeResult(text: nil, role: role, subrole: subrole, source: "unreadableRole")
        }

        // Step A: Non-empty AXValue (ignoring placeholder echo when charCount == 0)
        if let val = axValue {
            let trimmed = val.trimmingCharacters(in: .whitespacesAndNewlines)
            let isPlaceholderEcho: Bool = {
                guard numberOfCharacters == 0, let ph = placeholderValue else { return false }
                return trimmed == ph.trimmingCharacters(in: .whitespacesAndNewlines)
            }()
            if !trimmed.isEmpty && !isPlaceholderEcho {
                return AXTextProbeResult(text: val, role: role, subrole: subrole, source: "axValue")
            }
        }

        // Step B: AXNumberOfCharacters > 0 + AXStringForRange
        if let count = numberOfCharacters, count > 0 {
            if let rangeText = stringForRange,
               !rangeText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return AXTextProbeResult(text: rangeText, role: role, subrole: subrole, source: "stringForRange")
            }
            return AXTextProbeResult(text: "#chars:\(count)", role: role, subrole: subrole, source: "charCount")
        }

        // Step C: Child AXStaticText nodes (ProseMirror / Lexical contenteditable)
        let nonEmptyChildren = childStaticTexts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !nonEmptyChildren.isEmpty {
            return AXTextProbeResult(text: nonEmptyChildren.joined(separator: "\n"), role: role, subrole: subrole, source: "childStaticText")
        }

        // Step D: Confirmed empty ONLY when element actually proves text readability
        if numberOfCharacters == 0 || (axValue != nil && hasSelectedTextRange) {
            return AXTextProbeResult(text: "", role: role, subrole: subrole, source: "emptyConfirmed")
        }

        return AXTextProbeResult(text: nil, role: role, subrole: subrole, source: "unreadableEmpty")
    }
}

/// Pure candidate metadata for selecting the chat composer `AXTextArea` after switching app focus.
public struct AXComposerCandidate: Equatable, Sendable {
    public let index: Int
    public let role: String?
    public let insideWebArea: Bool
    public let isEnabled: Bool
    public let isHidden: Bool
    public let width: Double?
    public let height: Double?

    public init(
        index: Int,
        role: String?,
        insideWebArea: Bool,
        isEnabled: Bool = true,
        isHidden: Bool = false,
        width: Double? = nil,
        height: Double? = nil
    ) {
        self.index = index
        self.role = role
        self.insideWebArea = insideWebArea
        self.isEnabled = isEnabled
        self.isHidden = isHidden
        self.width = width
        self.height = height
    }
}

/// Pure, unit-testable selector for auto-focusing the bottom chat composer `AXTextArea` inside an `AXWebArea`.
/// Strictly permits ONLY enabled, non-hidden, non-trivial-size `AXTextArea` nodes inside `AXWebArea`
/// (never buttons or hidden 1x1 clipboard/xterm helper textareas), picking the LAST eligible match.
public enum AXComposerSelector {
    public static func isEligible(_ candidate: AXComposerCandidate) -> Bool {
        guard candidate.insideWebArea,
              candidate.role == "AXTextArea",
              candidate.isEnabled,
              !candidate.isHidden else {
            return false
        }
        if let w = candidate.width, w < 20.0 {
            return false
        }
        if let h = candidate.height, h < 10.0 {
            return false
        }
        return true
    }

    public static func selectComposerIndex(from candidates: [AXComposerCandidate]) -> Int? {
        candidates.last(where: isEligible)?.index
    }
}
