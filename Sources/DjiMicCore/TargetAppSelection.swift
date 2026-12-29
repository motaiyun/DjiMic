import Foundation

/// Lightweight, platform-neutral descriptor of a running macOS desktop application.
public struct RunningAppCandidate: Equatable, Sendable {
    public let bundleIdentifier: String?
    public let localizedName: String?
    public let processIdentifier: Int32

    public init(bundleIdentifier: String?, localizedName: String?, processIdentifier: Int32) {
        self.bundleIdentifier = bundleIdentifier
        self.localizedName = localizedName
        self.processIdentifier = processIdentifier
    }
}

/// Target desktop app routing mode for voice dictation hotkeys.
public enum TargetAppSelection: Equatable, Sendable {
    /// Keep whichever window is currently frontmost (no app switching).
    case universal
    /// Focus Antigravity before sending dictation hotkey.
    case antigravity
    /// Focus Codex / ChatGPT desktop app before sending dictation hotkey.
    case codex
    /// Focus Orca before sending dictation hotkey.
    case orca
    /// Focus a user-pinned running app by bundle ID & display name.
    case custom(bundleID: String, displayName: String)

    public static let presets: [TargetAppSelection] = [.universal, .antigravity, .codex, .orca]

    public var label: String {
        switch self {
        case .universal: return "通用（当前焦点窗口）"
        case .antigravity: return "Antigravity"
        case .codex: return "Codex / ChatGPT"
        case .orca: return "Orca"
        case .custom(_, let displayName): return displayName
        }
    }

    public var storageValue: String {
        switch self {
        case .universal: return "universal"
        case .antigravity: return "antigravity"
        case .codex: return "codex"
        case .orca: return "orca"
        case .custom(let bundleID, let displayName):
            return "custom:\(bundleID)|\(displayName)"
        }
    }

    public static func fromStorage(_ raw: String?) -> TargetAppSelection {
        guard let raw, !raw.isEmpty else { return .universal }
        switch raw {
        case "universal": return .universal
        case "antigravity": return .antigravity
        case "codex": return .codex
        case "orca": return .orca
        default:
            if raw.hasPrefix("custom:") {
                let body = String(raw.dropFirst("custom:".count))
                let parts = body.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
                let bundleID = parts.first.map(String.init) ?? ""
                let displayName = (parts.count > 1 ? String(parts[1]) : bundleID)
                guard !bundleID.isEmpty || !displayName.isEmpty else { return .universal }
                return .custom(bundleID: bundleID, displayName: displayName)
            }
            return .universal
        }
    }

    /// Normalize a running app pick to a built-in preset when it matches Antigravity/Codex/Orca,
    /// otherwise return `.custom(bundleID:displayName:)`.
    public static func fromCandidate(_ candidate: RunningAppCandidate) -> TargetAppSelection {
        for preset in [TargetAppSelection.antigravity, .codex, .orca] {
            if preset.match(in: [candidate]) != nil {
                return preset
            }
        }
        let bid = candidate.bundleIdentifier ?? ""
        let name = candidate.localizedName ?? (bid.isEmpty ? "Unknown App" : bid)
        return .custom(bundleID: bid, displayName: name)
    }

    /// Resolve the matching running application candidate, or `nil` for `.universal` or when not running.
    public func match(in candidates: [RunningAppCandidate]) -> RunningAppCandidate? {
        switch self {
        case .universal:
            return nil

        case .antigravity:
            return candidates.first { c in
                let bid = (c.bundleIdentifier ?? "").lowercased()
                let name = (c.localizedName ?? "").lowercased()
                return bid == "com.google.antigravity" || bid.contains("antigravity") || name == "antigravity"
            }

        case .codex:
            if let exact = candidates.first(where: { c in
                let bid = (c.bundleIdentifier ?? "").lowercased()
                let name = (c.localizedName ?? "").lowercased()
                return bid == "com.openai.codex" || bid.contains("codex") || name == "codex"
            }) {
                return exact
            }
            return candidates.first { c in
                let bid = (c.bundleIdentifier ?? "").lowercased()
                let name = (c.localizedName ?? "").lowercased()
                return bid == "com.openai.chat" || name == "chatgpt"
            }

        case .orca:
            return candidates.first { c in
                let bid = (c.bundleIdentifier ?? "").lowercased()
                let name = (c.localizedName ?? "").lowercased()
                return bid == "com.stablyai.orca" || name == "orca"
            }

        case .custom(let targetBundleID, let targetName):
            let lowerID = targetBundleID.lowercased()
            if !lowerID.isEmpty,
               let byID = candidates.first(where: { ($0.bundleIdentifier ?? "").lowercased() == lowerID }) {
                return byID
            }
            let lowerName = targetName.lowercased()
            guard !lowerName.isEmpty else { return nil }
            return candidates.first { ($0.localizedName ?? "").lowercased() == lowerName }
        }
    }
}

/// App-aware shortcut profile resolved either from the pinned Target App or (in `.universal` mode)
/// from the currently frontmost desktop application at trigger time.
public enum EffectiveAppProfile: String, Equatable, Sendable {
    case antigravity
    case codex
    case generic

    public var displayName: String {
        switch self {
        case .antigravity: return "Antigravity"
        case .codex: return "Codex"
        case .generic: return "通用"
        }
    }

    public static func classify(_ candidate: RunningAppCandidate?) -> EffectiveAppProfile {
        guard let candidate else { return .generic }
        let bid = (candidate.bundleIdentifier ?? "").lowercased()
        let name = (candidate.localizedName ?? "").lowercased()
        if bid == "com.google.antigravity" || bid.contains("antigravity") || name == "antigravity" {
            return .antigravity
        }
        if bid == "com.openai.codex" || bid == "com.openai.chat" || bid.contains("codex") || name == "codex" || name == "chatgpt" {
            return .codex
        }
        return .generic
    }

    public static func resolve(targetApp: TargetAppSelection, frontmost: RunningAppCandidate?) -> EffectiveAppProfile {
        switch targetApp {
        case .antigravity:
            return .antigravity
        case .codex:
            return .codex
        case .orca:
            return .generic
        case .custom(let bundleID, let displayName):
            return classify(RunningAppCandidate(bundleIdentifier: bundleID, localizedName: displayName, processIdentifier: 0))
        case .universal:
            return classify(frontmost)
        }
    }
}

/// Pure focus-cycling state machine toggling macOS foreground focus between Antigravity and Codex.
public struct AppFocusCycle: Sendable {
    public enum PairApp: String, Equatable, Sendable {
        case antigravity
        case codex

        public var displayName: String {
            switch self {
            case .antigravity: return "Antigravity"
            case .codex: return "Codex"
            }
        }

        public var targetSelection: TargetAppSelection {
            switch self {
            case .antigravity: return .antigravity
            case .codex: return .codex
            }
        }
    }

    public struct Decision: Equatable, Sendable {
        public let target: PairApp
        public let candidate: RunningAppCandidate

        public init(target: PairApp, candidate: RunningAppCandidate) {
            self.target = target
            self.candidate = candidate
        }
    }

    public private(set) var lastSwitched: PairApp?

    public init(lastSwitched: PairApp? = nil) {
        self.lastSwitched = lastSwitched
    }

    /// Compute the next app to activate among running regular desktop applications:
    /// - Frontmost == Antigravity -> Codex (fallback Antigravity if Codex not running)
    /// - Frontmost == Codex -> Antigravity (fallback Codex if Antigravity not running)
    /// - Frontmost == neither -> opposite of `lastSwitched` (defaulting 1st-ever switch to Antigravity)
    public mutating func nextTarget(
        frontmost: RunningAppCandidate?,
        runningCandidates: [RunningAppCandidate]
    ) -> Decision? {
        let ag = TargetAppSelection.antigravity.match(in: runningCandidates)
        let codex = TargetAppSelection.codex.match(in: runningCandidates)

        guard ag != nil || codex != nil else { return nil }

        let desired: PairApp
        switch EffectiveAppProfile.classify(frontmost) {
        case .antigravity:
            desired = .codex
        case .codex:
            desired = .antigravity
        case .generic:
            desired = (lastSwitched == .antigravity) ? .codex : .antigravity
        }

        let chosen: Decision
        switch desired {
        case .antigravity:
            if let ag {
                chosen = Decision(target: .antigravity, candidate: ag)
            } else if let codex {
                chosen = Decision(target: .codex, candidate: codex)
            } else {
                return nil
            }
        case .codex:
            if let codex {
                chosen = Decision(target: .codex, candidate: codex)
            } else if let ag {
                chosen = Decision(target: .antigravity, candidate: ag)
            } else {
                return nil
            }
        }

        lastSwitched = chosen.target
        return chosen
    }
}
