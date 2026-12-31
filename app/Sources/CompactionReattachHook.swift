import Foundation

// MARK: - Compaction Reattach Hook

/// Lightweight hook plugin for compaction-proof MCP auto-reattach.
/// Builds the continuation payload with enabled pre-registered `@MCP` mentions and delegates
/// all UI delivery, turn-idle gating, draft protection, and fallback handling to `SafeTurnDispatcher`.
enum CompactionReattachHook {
  static let kind = "compaction_reattach"

  static func buildDelivery(
    convId: String,
    source: String,
    customMessage: String?,
    extraMentions: [String],
    allowBackgroundSwitch: Bool,
    fallbackPrefill: Bool,
    ackedQueued: Bool,
    lastReason: String,
    preregisterStore: McpPreregisterStore
  ) -> SafeTurnDispatcher.DeliveryRequest {
    let (mentions, entries) = SafeTurnDispatcher.buildMentions(
      store: preregisterStore,
      extraMentions: extraMentions,
      includeAllEnabledPreregistered: true
    )
    let baseText = (customMessage?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
      ?? "Continue previous task (MCP re-attached)."
    let messageText = SafeTurnDispatcher.appendMissingMentions(
      to: baseText,
      mentionNames: entries.map(\.name),
      preregisterStore: preregisterStore
    )
    _ = mentions
    return SafeTurnDispatcher.DeliveryRequest(
      convId: convId,
      source: source,
      messageText: messageText,
      mentionNames: entries.map(\.name),
      allowBackgroundSwitch: allowBackgroundSwitch,
      fallbackPrefill: fallbackPrefill,
      pulseReason: "compaction_reattach",
      attentionReasonKey: "attention.reason.reattach_draft",
      attentionDetailPrefix: "Auto re-attach failed",
      ackedQueued: ackedQueued,
      lastReason: lastReason
    )
  }
}
