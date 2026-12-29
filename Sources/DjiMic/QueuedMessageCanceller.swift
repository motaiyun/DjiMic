import ApplicationServices
import DjiMicCore
import Foundation

enum QueuedDeleteResult: Equatable {
    case deleted(label: String)
    case noneFound
    case notAuthorized
}

enum ComposerFocusResult: Equatable {
    case alreadyFocused(role: String)
    case focusedViaAttribute(role: String, matchedCount: Int, visited: Int)
    case focusedViaPress(role: String, matchedCount: Int, visited: Int)
    case notFound(sawWebArea: Bool, visited: Int)
    case notAuthorized
}

/// Safe, non-blocking macOS Accessibility (`AXUIElement`) helper for:
/// 1. Withdrawing the most recently queued message (LIFO) in Antigravity Desktop or Codex Desktop
///    with zero confirmation modals and strict false-positive guards.
/// 2. Reading the focused composer element's text snapshot (including Chromium/ProseMirror contenteditable)
///    for Smart AX Auto-Return.
/// 3. Ensuring the chat composer `AXTextArea` receives keyboard caret focus after switching between
///    Antigravity and Codex.
final class QueuedMessageCanceller {
    private static let axQueue = DispatchQueue(label: "com.laomo.djimic.ax", qos: .userInteractive)
    private static let maxDepth = 40
    private static let maxVisitedNodes = 6_000

    private struct MatchedButton {
        let element: AXUIElement
        let label: String
    }

    private struct WalkOutcome {
        var matches: [MatchedButton] = []
        var sawWebArea = false
        var visited = 0
    }

    // MARK: - Idempotent AX Activation

    private static func ensureEnhancedAccessibility(appEl: AXUIElement, includeManual: Bool) {
        if boolAttr(appEl, "AXEnhancedUserInterface") != true {
            _ = AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        }
        if includeManual && boolAttr(appEl, "AXManualAccessibility") != true {
            _ = AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }
    }

    // MARK: - Focused Element Text Probe (for Smart AX Auto-Return)

    /// Non-blocking AX probe of the focused composer in `pid` (runs on `axQueue`, returns on `main`).
    static func probeFocusedTextAsync(pid: pid_t, completion: @escaping (AXTextProbeResult) -> Void) {
        guard AXIsProcessTrusted(), pid > 0 else {
            DispatchQueue.main.async {
                completion(AXTextProbeResult(text: nil, role: nil, source: "notAuthorized"))
            }
            return
        }
        axQueue.async {
            let probe = probeFocusedTextSync(pid: pid)
            DispatchQueue.main.async {
                completion(probe)
            }
        }
    }

    private static func probeFocusedTextSync(pid: pid_t) -> AXTextProbeResult {
        let appEl = AXUIElementCreateApplication(pid)
        ensureEnhancedAccessibility(appEl: appEl, includeManual: false)

        guard var target = resolveInitialFocusedElement(appEl: appEl, pid: pid) else {
            return AXTextProbeResult(text: nil, role: nil, source: "noFocusedElement")
        }

        // If focus landed on AXWebArea (common on Chromium WebContentsView), drill down to focused descendant
        if stringAttr(target, kAXRoleAttribute) == "AXWebArea" {
            if let innerFocused = elementAttr(target, kAXFocusedUIElementAttribute),
               !CFEqual(innerFocused, target) {
                target = innerFocused
            } else if let descendant = findFocusedEditableDescendant(in: target, maxDepth: 12, maxNodes: 400) {
                target = descendant
            }
        }

        // Climb to Chromium's AXEditableAncestor when focus landed on a child <p>/AXGroup/AXStaticText inside ProseMirror
        var role = stringAttr(target, kAXRoleAttribute)
        let editableAncestor = elementAttr(target, "AXEditableAncestor")
        if let ancestor = editableAncestor,
           !(role.map { AXTextExtraction.primaryTextRoles.contains($0) } ?? false) {
            target = ancestor
            role = stringAttr(target, kAXRoleAttribute)
        }

        let subrole = stringAttr(target, kAXSubroleAttribute)
        let numberOfChars = intAttr(target, kAXNumberOfCharactersAttribute)
        let hasSelectedRange = hasAttrValue(target, kAXSelectedTextRangeAttribute)
        let hasEditableAncestor = (editableAncestor != nil) || (elementAttr(target, "AXEditableAncestor") != nil)

        guard AXTextExtraction.isReadableTextRole(
            role: role,
            hasNumberOfCharacters: numberOfChars != nil,
            hasSelectedTextRange: hasSelectedRange,
            hasEditableAncestor: hasEditableAncestor
        ) else {
            return AXTextProbeResult(text: nil, role: role, subrole: subrole, source: "unreadableRole")
        }

        let axValue = stringAttr(target, kAXValueAttribute)
        let placeholder = stringAttr(target, kAXPlaceholderValueAttribute)

        var rangeString: String?
        if let count = numberOfChars, count > 0 {
            var range = CFRange(location: 0, length: min(count, 4096))
            if let rangeVal = AXValueCreate(.cfRange, &range) {
                var strRef: CFTypeRef?
                if AXUIElementCopyParameterizedAttributeValue(
                    target,
                    kAXStringForRangeParameterizedAttribute as CFString,
                    rangeVal,
                    &strRef
                ) == .success {
                    rangeString = strRef as? String
                }
            }
        }

        // Walk child AXStaticText nodes ONLY if Step A and Step B did not already yield non-empty text
        let axValueNonEmpty = !(axValue?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let rangeNonEmpty = !(rangeString?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        var childStaticTexts: [String] = []
        if !axValueNonEmpty && !rangeNonEmpty {
            var visited = 0
            collectChildStaticTexts(from: target, depth: 0, maxDepth: 8, maxNodes: 250, visited: &visited, out: &childStaticTexts)
        }

        return AXTextExtraction.resolve(
            role: role,
            subrole: subrole,
            axValue: axValue,
            placeholderValue: placeholder,
            numberOfCharacters: numberOfChars,
            stringForRange: rangeString,
            childStaticTexts: childStaticTexts,
            hasSelectedTextRange: hasSelectedRange,
            hasEditableAncestor: hasEditableAncestor
        )
    }

    private static func resolveInitialFocusedElement(appEl: AXUIElement, pid: pid_t) -> AXUIElement? {
        if let el = elementAttr(appEl, kAXFocusedUIElementAttribute) {
            return el
        }
        let sysWide = AXUIElementCreateSystemWide()
        if let el = elementAttr(sysWide, kAXFocusedUIElementAttribute) {
            var elPid: pid_t = 0
            if AXUIElementGetPid(el, &elPid) == .success && elPid == pid {
                return el
            }
        }
        return nil
    }

    private static func findFocusedEditableDescendant(in root: AXUIElement, maxDepth: Int, maxNodes: Int) -> AXUIElement? {
        var visited = 0
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var idx = 0
        while idx < queue.count && visited < maxNodes {
            let (node, depth) = queue[idx]
            idx += 1
            visited += 1
            if depth > 0 {
                let r = stringAttr(node, kAXRoleAttribute)
                let isFocused = boolAttr(node, kAXFocusedAttribute) == true
                if isFocused && (r.map { AXTextExtraction.primaryTextRoles.contains($0) } ?? false) {
                    return node
                }
            }
            if depth < maxDepth {
                for kid in children(of: node) {
                    queue.append((kid, depth + 1))
                }
            }
        }
        return nil
    }

    private static func collectChildStaticTexts(
        from node: AXUIElement,
        depth: Int,
        maxDepth: Int,
        maxNodes: Int,
        visited: inout Int,
        out: inout [String]
    ) {
        guard depth <= maxDepth, visited < maxNodes else { return }
        visited += 1

        if depth > 0, stringAttr(node, kAXRoleAttribute) == "AXStaticText" {
            if let v = stringAttr(node, kAXValueAttribute),
               !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                out.append(v)
            }
            return
        }

        for kid in children(of: node) {
            if visited >= maxNodes { break }
            collectChildStaticTexts(from: kid, depth: depth + 1, maxDepth: maxDepth, maxNodes: maxNodes, visited: &visited, out: &out)
        }
    }

    // MARK: - Composer Auto-Focus After App Focus Switch

    /// Non-blocking AX check + auto-focus of the chat composer `AXTextArea` inside `pid`.
    /// Runs off-main on `axQueue` and invokes `completion` on `main`.
    /// Never focuses or presses buttons (`AXButton`) — strictly targets verified `AXTextArea` inside `AXWebArea`.
    static func ensureComposerFocusedAsync(
        pid: pid_t,
        profile: EffectiveAppProfile,
        completion: @escaping (ComposerFocusResult) -> Void
    ) {
        guard AXIsProcessTrusted(), pid > 0 else {
            DispatchQueue.main.async { completion(.notAuthorized) }
            return
        }

        axQueue.async {
            let appEl = AXUIElementCreateApplication(pid)
            ensureEnhancedAccessibility(appEl: appEl, includeManual: profile == .antigravity)

            let first = ensureComposerFocusedSync(appEl: appEl, pid: pid)
            if case .notFound(let sawWebArea, _) = first, !sawWebArea {
                axQueue.asyncAfter(deadline: .now() + 0.065) {
                    let retry = ensureComposerFocusedSync(appEl: appEl, pid: pid)
                    DispatchQueue.main.async { completion(retry) }
                }
                return
            }
            DispatchQueue.main.async { completion(first) }
        }
    }

    private struct ComposerWalkOutcome {
        var elements: [AXUIElement] = []
        var candidates: [AXComposerCandidate] = []
        var sawWebArea = false
        var visited = 0
    }

    private static func ensureComposerFocusedSync(appEl: AXUIElement, pid: pid_t) -> ComposerFocusResult {
        // Step 1: Check if keyboard focus is ALREADY inside an editable text input
        if let alreadyRole = alreadyFocusedEditableRole(appEl: appEl, pid: pid) {
            return .alreadyFocused(role: alreadyRole)
        }

        // Step 2: Bounded walk of focused/main window's AXWebArea for composer AXTextArea candidates
        guard let window = focusedOrMainWindow(of: appEl) else {
            return .notFound(sawWebArea: false, visited: 0)
        }

        var outcome = ComposerWalkOutcome()
        walkForComposerTextAreas(element: window, depth: 0, insideWebArea: false, outcome: &outcome)

        let eligibleCount = outcome.candidates.filter { AXComposerSelector.isEligible($0) }.count
        guard let selectedIndex = AXComposerSelector.selectComposerIndex(from: outcome.candidates),
              selectedIndex >= 0,
              selectedIndex < outcome.elements.count else {
            return .notFound(sawWebArea: outcome.sawWebArea, visited: outcome.visited)
        }

        let textArea = outcome.elements[selectedIndex]
        // Ironclad safety check right before mutating focus or invoking AXPress: must be AXTextArea (never a button)
        guard stringAttr(textArea, kAXRoleAttribute) == "AXTextArea" else {
            return .notFound(sawWebArea: outcome.sawWebArea, visited: outcome.visited)
        }

        let focusErr = AXUIElementSetAttributeValue(textArea, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        if focusErr == .success {
            return .focusedViaAttribute(role: "AXTextArea", matchedCount: eligibleCount, visited: outcome.visited)
        }

        let pressErr = AXUIElementPerformAction(textArea, kAXPressAction as CFString)
        if pressErr == .success {
            return .focusedViaPress(role: "AXTextArea", matchedCount: eligibleCount, visited: outcome.visited)
        }

        Log.write("切焦点后聚焦 AXTextArea 失败 (focusErr=\(focusErr.rawValue), pressErr=\(pressErr.rawValue), candidates=\(eligibleCount), visited=\(outcome.visited))")
        return .notFound(sawWebArea: outcome.sawWebArea, visited: outcome.visited)
    }

    private static func alreadyFocusedEditableRole(appEl: AXUIElement, pid: pid_t) -> String? {
        guard var target = resolveInitialFocusedElement(appEl: appEl, pid: pid) else {
            return nil
        }

        if stringAttr(target, kAXRoleAttribute) == "AXWebArea" {
            if let innerFocused = elementAttr(target, kAXFocusedUIElementAttribute),
               !CFEqual(innerFocused, target) {
                target = innerFocused
            } else if let descendant = findFocusedEditableDescendant(in: target, maxDepth: 12, maxNodes: 400) {
                target = descendant
            }
        }

        var role = stringAttr(target, kAXRoleAttribute)
        let editableAncestor = elementAttr(target, "AXEditableAncestor")
        if let ancestor = editableAncestor,
           !(role.map { AXTextExtraction.primaryTextRoles.contains($0) } ?? false) {
            target = ancestor
            role = stringAttr(target, kAXRoleAttribute)
        }

        guard boolAttr(target, kAXEnabledAttribute) != false else {
            return nil
        }

        let hasNumberOfChars = (intAttr(target, kAXNumberOfCharactersAttribute) != nil)
        let hasSelectedRange = hasAttrValue(target, kAXSelectedTextRangeAttribute)
        let hasEditableAncestor = (editableAncestor != nil) || (elementAttr(target, "AXEditableAncestor") != nil)

        guard AXTextExtraction.isReadableTextRole(
            role: role,
            hasNumberOfCharacters: hasNumberOfChars,
            hasSelectedTextRange: hasSelectedRange,
            hasEditableAncestor: hasEditableAncestor
        ) else {
            return nil
        }
        return role ?? "AXTextArea"
    }

    private static func walkForComposerTextAreas(
        element: AXUIElement,
        depth: Int,
        insideWebArea: Bool,
        outcome: inout ComposerWalkOutcome
    ) {
        guard depth <= maxDepth, outcome.visited < maxVisitedNodes else { return }
        outcome.visited += 1

        let role = stringAttr(element, kAXRoleAttribute)
        let nowInsideWebArea = insideWebArea || (role == "AXWebArea")
        if role == "AXWebArea" {
            outcome.sawWebArea = true
        }

        if nowInsideWebArea && role == "AXTextArea" {
            let enabled = boolAttr(element, kAXEnabledAttribute) ?? true
            let hidden = boolAttr(element, "AXHidden") ?? false
            let size = sizeAttr(element)
            let idx = outcome.elements.count
            outcome.elements.append(element)
            outcome.candidates.append(AXComposerCandidate(
                index: idx,
                role: role,
                insideWebArea: true,
                isEnabled: enabled,
                isHidden: hidden,
                width: size.map { Double($0.width) },
                height: size.map { Double($0.height) }
            ))
            return
        }

        for kid in children(of: element) {
            if outcome.visited >= maxVisitedNodes { break }
            walkForComposerTextAreas(element: kid, depth: depth + 1, insideWebArea: nowInsideWebArea, outcome: &outcome)
        }
    }

    // MARK: - Queued Message LIFO Delete (for Triple-Click)

    /// Attempt to press the latest queued-message Delete/Cancel button in `pid` for `profile`.
    /// Runs off-main on `axQueue` so UI never freezes; retries once after 65ms if Chromium's `AXWebArea`
    /// has not yet materialized after enabling `AXEnhancedUserInterface`.
    static func tryDeleteLatestQueuedMessage(
        pid: pid_t,
        profile: EffectiveAppProfile,
        completion: @escaping (QueuedDeleteResult) -> Void
    ) {
        guard profile == .antigravity || profile == .codex else {
            DispatchQueue.main.async { completion(.noneFound) }
            return
        }
        guard AXIsProcessTrusted(), pid > 0 else {
            DispatchQueue.main.async { completion(.notAuthorized) }
            return
        }

        axQueue.async {
            let appEl = AXUIElementCreateApplication(pid)
            ensureEnhancedAccessibility(appEl: appEl, includeManual: profile == .antigravity)

            let first = scanAndPress(appEl: appEl, profile: profile)
            switch first {
            case .deleted(let label):
                DispatchQueue.main.async { completion(.deleted(label: label)) }
            case .notAuthorized:
                DispatchQueue.main.async { completion(.notAuthorized) }
            case .noneFound(let sawWebArea):
                if sawWebArea {
                    DispatchQueue.main.async { completion(.noneFound) }
                } else {
                    axQueue.asyncAfter(deadline: .now() + 0.065) {
                        let retry = scanAndPress(appEl: appEl, profile: profile)
                        DispatchQueue.main.async {
                            switch retry {
                            case .deleted(let label):
                                completion(.deleted(label: label))
                            case .notAuthorized:
                                completion(.notAuthorized)
                            case .noneFound:
                                completion(.noneFound)
                            }
                        }
                    }
                }
            }
        }
    }

    private enum InternalAttempt {
        case deleted(label: String)
        case noneFound(sawWebArea: Bool)
        case notAuthorized
    }

    private static func scanAndPress(appEl: AXUIElement, profile: EffectiveAppProfile) -> InternalAttempt {
        guard let window = focusedOrMainWindow(of: appEl) else {
            return .noneFound(sawWebArea: false)
        }

        var outcome = WalkOutcome()
        walk(
            element: window,
            profile: profile,
            depth: 0,
            insideAntigravityQueued: false,
            parentHasQueuedSibling: false,
            outcome: &outcome
        )

        // Pick LAST enabled matching button (LIFO = withdraws the most recently queued message)
        guard let target = outcome.matches.last else {
            Log.write("AX 未找到可撤回的排队消息按钮 (\(profile.displayName), webArea=\(outcome.sawWebArea), visited=\(outcome.visited))，回退 ⌘Z")
            return .noneFound(sawWebArea: outcome.sawWebArea)
        }

        let pressErr = AXUIElementPerformAction(target.element, kAXPressAction as CFString)
        if pressErr == .success {
            Log.write("AX 已撤回最新排队消息 (\(profile.displayName)): 「\(target.label)」(matched=\(outcome.matches.count), visited=\(outcome.visited))")
            return .deleted(label: target.label)
        } else {
            Log.write("AXPress 失败 (\(profile.displayName), err=\(pressErr.rawValue), label=「\(target.label)」)，回退 ⌘Z")
            return .noneFound(sawWebArea: outcome.sawWebArea)
        }
    }

    private static func focusedOrMainWindow(of appEl: AXUIElement) -> AXUIElement? {
        for attr in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            if let win = elementAttr(appEl, attr) {
                return win
            }
        }
        var windowsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &windowsRef) == .success,
           let windows = windowsRef as? [AXUIElement],
           let first = windows.first {
            return first
        }
        return nil
    }

    private static func elementAttr(_ el: AXUIElement, _ attr: String) -> AXUIElement? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &val) == .success,
              let ref = val,
              CFGetTypeID(ref) == AXUIElementGetTypeID() else {
            return nil
        }
        return (ref as! AXUIElement)
    }

    private static func hasAttrValue(_ el: AXUIElement, _ attr: String) -> Bool {
        var val: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, attr as CFString, &val) == .success && val != nil
    }

    private static func stringAttr(_ el: AXUIElement, _ attr: String) -> String? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &val) == .success else { return nil }
        return val as? String
    }

    private static func intAttr(_ el: AXUIElement, _ attr: String) -> Int? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &val) == .success else { return nil }
        return (val as? NSNumber)?.intValue
    }

    private static func boolAttr(_ el: AXUIElement, _ attr: String) -> Bool? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &val) == .success else { return nil }
        if let b = val as? Bool { return b }
        if let n = val as? NSNumber { return n.boolValue }
        return nil
    }

    private static func sizeAttr(_ el: AXUIElement) -> CGSize? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &val) == .success,
              let ref = val,
              CFGetTypeID(ref) == AXValueGetTypeID() else {
            return nil
        }
        let axVal = ref as! AXValue
        guard AXValueGetType(axVal) == .cgSize else { return nil }
        var size = CGSize.zero
        return AXValueGetValue(axVal, .cgSize, &size) ? size : nil
    }

    private static func children(of el: AXUIElement) -> [AXUIElement] {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &val) == .success,
              let arr = val as? [AXUIElement] else {
            return []
        }
        return arr
    }

    private static func walk(
        element: AXUIElement,
        profile: EffectiveAppProfile,
        depth: Int,
        insideAntigravityQueued: Bool,
        parentHasQueuedSibling: Bool,
        outcome: inout WalkOutcome
    ) {
        guard depth <= maxDepth, outcome.visited < maxVisitedNodes else { return }
        outcome.visited += 1

        let role = stringAttr(element, kAXRoleAttribute)
        if role == "AXWebArea" {
            outcome.sawWebArea = true
        }

        let desc = stringAttr(element, kAXDescriptionAttribute)
        let title = stringAttr(element, kAXTitleAttribute)

        let nowInsideQueued = insideAntigravityQueued ||
            (profile == .antigravity && QueuedMessageMatcher.isAntigravityQueuedContainer(role: role, description: desc, title: title))

        if role == "AXButton" {
            let enabled = boolAttr(element, kAXEnabledAttribute) ?? true
            if enabled {
                let matched: Bool
                switch profile {
                case .codex:
                    matched = QueuedMessageMatcher.isCodexDeleteQueuedButton(role: role, description: desc, title: title)
                case .antigravity:
                    matched = QueuedMessageMatcher.isAntigravityPath1DeleteButton(
                        role: role,
                        description: desc,
                        title: title,
                        insideQueuedContainer: nowInsideQueued,
                        hasQueuedSiblingAction: parentHasQueuedSibling
                    ) || QueuedMessageMatcher.isAntigravityPath2CancelButton(role: role, description: desc, title: title)
                case .generic:
                    matched = false
                }

                if matched {
                    let display = (desc?.isEmpty == false ? desc : title) ?? "Delete"
                    outcome.matches.append(MatchedButton(element: element, label: display))
                }
            }
            return
        }

        let kids = children(of: element)
        guard !kids.isEmpty else { return }

        var kidsHaveSiblingAction = false
        if profile == .antigravity && nowInsideQueued && kids.count <= 12 {
            for kid in kids {
                let kRole = stringAttr(kid, kAXRoleAttribute)
                if kRole == "AXButton" {
                    let kDesc = stringAttr(kid, kAXDescriptionAttribute)
                    let kTitle = stringAttr(kid, kAXTitleAttribute)
                    if QueuedMessageMatcher.isAntigravityQueuedSiblingAction(role: kRole, description: kDesc, title: kTitle) {
                        kidsHaveSiblingAction = true
                        break
                    }
                }
            }
        }

        for kid in kids {
            if outcome.visited >= maxVisitedNodes { break }
            walk(
                element: kid,
                profile: profile,
                depth: depth + 1,
                insideAntigravityQueued: nowInsideQueued,
                parentHasQueuedSibling: kidsHaveSiblingAction,
                outcome: &outcome
            )
        }
    }
}
