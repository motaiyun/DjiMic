import Foundation

/// Pure, zero-false-positive Accessibility attribute matchers for deleting the latest queued message
/// in Antigravity Desktop (`com.google.antigravity`) and Codex / ChatGPT Desktop (`com.openai.codex`).
///
/// Safety invariants (verified against installed EN / zh-CN / zh-TW bundles):
/// - Codex: ONLY matches explicit `"Delete queued message N"` / `"删除队列中第N条消息"` / `"刪除佇列中的第N則訊息"`.
/// - Antigravity Path 1: NEVER matches bare `"Delete"` / `"删除"` globally; requires ancestor landmark
///   `AXGroup` titled/described as `"Queued messages"` / `"排队消息"` / `"佇列訊息"` (plus sibling check for bare labels).
/// - Antigravity Path 2: ONLY matches explicit `"Cancel sending message"` / `"取消发送消息"` / `"取消傳送訊息"`.
/// - Guarantees we can NEVER accidentally click `"Delete Chat"`, `"Delete Thread"`, or `"Close Window"`.
public enum QueuedMessageMatcher {
    private static func normalized(_ text: String?) -> String {
        (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Antigravity Path 1 landmark container (`AXGroup` with exact queued-messages landmark label).
    public static func isAntigravityQueuedContainer(role: String?, description: String?, title: String?) -> Bool {
        guard role == "AXGroup" else { return false }
        for raw in [description, title] {
            let s = normalized(raw)
            let lower = s.lowercased()
            if lower == "queued messages" || s == "排队消息" || s == "佇列訊息" {
                return true
            }
        }
        return false
    }

    /// Helper identifying sibling buttons inside an Antigravity queued item group (`Send now` / `Edit`)
    /// used as an extra guard when matching bare `"Delete"` / `"删除"` labels inside the queued container.
    public static func isAntigravityQueuedSiblingAction(role: String?, description: String?, title: String?) -> Bool {
        guard role == "AXButton" else { return false }
        for raw in [description, title] {
            let s = normalized(raw)
            let lower = s.lowercased()
            if lower == "send now" || lower.hasPrefix("send now:") ||
               lower == "edit" || lower.hasPrefix("edit:") ||
               s == "立即发送" || s.hasPrefix("立即发送：") || s.hasPrefix("立即发送:") ||
               s == "立即傳送" || s.hasPrefix("立即傳送：") || s.hasPrefix("立即傳送:") ||
               s == "编辑" || s.hasPrefix("编辑：") || s.hasPrefix("编辑:") ||
               s == "編輯" || s.hasPrefix("編輯：") || s.hasPrefix("編輯:") {
                return true
            }
        }
        return false
    }

    /// Antigravity Path 1 delete button inside the queued messages region.
    public static func isAntigravityPath1DeleteButton(
        role: String?,
        description: String?,
        title: String?,
        insideQueuedContainer: Bool,
        hasQueuedSiblingAction: Bool
    ) -> Bool {
        guard insideQueuedContainer, role == "AXButton" else { return false }
        for raw in [description, title] {
            let s = normalized(raw)
            guard !s.isEmpty else { continue }
            let lower = s.lowercased()
            // Prefixed form (`Delete: <preview>` / `删除：<preview>`) is unambiguous inside the queued region
            if lower.hasPrefix("delete:") ||
               s.hasPrefix("删除：") || s.hasPrefix("删除:") ||
               s.hasPrefix("刪除：") || s.hasPrefix("刪除:") {
                return true
            }
            // Bare form additionally requires a sibling Send-Now / Edit button in the same parent group
            if hasQueuedSiblingAction && (lower == "delete" || s == "删除" || s == "刪除") {
                return true
            }
        }
        return false
    }

    /// Antigravity Path 2 inline pending message cancel button (globally unambiguous).
    public static func isAntigravityPath2CancelButton(role: String?, description: String?, title: String?) -> Bool {
        guard role == "AXButton" else { return false }
        for raw in [description, title] {
            let s = normalized(raw)
            guard !s.isEmpty else { continue }
            let lower = s.lowercased()
            if lower == "cancel sending message" || lower.hasPrefix("cancel sending message:") ||
               s == "取消发送消息" || s.hasPrefix("取消发送消息：") || s.hasPrefix("取消发送消息:") ||
               s == "取消傳送訊息" || s.hasPrefix("取消傳送訊息：") || s.hasPrefix("取消傳送訊息:") {
                return true
            }
        }
        return false
    }

    /// Codex / ChatGPT Desktop delete queued message button (globally unambiguous).
    public static func isCodexDeleteQueuedButton(role: String?, description: String?, title: String?) -> Bool {
        guard role == "AXButton" else { return false }
        for raw in [description, title] {
            let s = normalized(raw)
            guard !s.isEmpty else { continue }
            let lower = s.lowercased()
            if lower.hasPrefix("delete queued message ") {
                return true
            }
            if s.hasPrefix("删除队列中第") && s.hasSuffix("条消息") {
                return true
            }
            if s.hasPrefix("刪除佇列中的第") && s.hasSuffix("則訊息") {
                return true
            }
        }
        return false
    }
}
