import Foundation

// MARK: - GSB Subagent Parent-Wakeup Hook

/// Lightweight hook plugin for waking a parent Gemini conversation when one or more
/// `gsb agent` subagent tasks reach a terminal state (`completed`, `failed`, `timed_out`).
/// Supports single-task deliveries and 5-second `batch_window` coalescing for concurrent
/// fan-out tasks, while ensuring `@Gemini Shell Bridge` is attached so a parent session
/// that compacted while waiting self-heals in the same Fresh Turn.
enum AgentWakeupHook {
  static let kind = "gsb_task_done"

  struct WakeItem {
    let reqId: String?
    let taskId: String
    let turn: Int
    let role: String
    let resultPath: String
    let taskStatus: String
    let taskOutcome: String
    let wakeGroup: String
    let message: String
    let ensureMcpMentions: [String]
    let allowBackgroundSwitch: Bool
    let fallbackPrefill: Bool
    let source: String
  }

  static func combinedMentions(items: [WakeItem]) -> [String] {
    var out: [String] = []
    var seen = Set<String>()
    func add(_ raw: String) {
      let clean = McpPreregisterStore.cleanMcpName(raw)
      guard !clean.isEmpty else { return }
      if seen.insert(clean.lowercased()).inserted {
        out.append(clean)
      }
    }
    for item in items {
      for m in item.ensureMcpMentions {
        add(m)
      }
    }
    if out.isEmpty {
      add(SafeTurnDispatcher.localBridgeMcpName)
    }
    return out
  }

  static func buildCombinedMessage(items: [WakeItem]) -> String {
    guard !items.isEmpty else { return "" }
    if items.count == 1 {
      let single = items[0]
      let trimmed = single.message.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmed.isEmpty {
        return trimmed
      }
      let rolePart = single.role.isEmpty ? "" : " role=\(single.role)"
      let statusPart = single.taskStatus.isEmpty ? "completed" : single.taskStatus
      let outcomePart = single.taskOutcome.isEmpty ? "" : "/\(single.taskOutcome)"
      var lines = ["[GSB Subagent Done]\(rolePart) task_id=\(single.taskId) status=\(statusPart)\(outcomePart)"]
      if !single.resultPath.isEmpty {
        lines.append("Result: \(single.resultPath)")
      }
      lines.append("Please read the result file and continue the task.")
      return lines.joined(separator: "\n")
    }

    var lines: [String] = ["[GSB Subagent Batch Done] \(items.count) tasks finished:"]
    for item in items {
      let statusPart = item.taskStatus.isEmpty ? "completed" : item.taskStatus
      let outcomePart = item.taskOutcome.isEmpty ? "" : "/\(item.taskOutcome)"
      let label = item.role.isEmpty ? item.taskId : "\(item.role) (\(item.taskId))"
      if !item.resultPath.isEmpty {
        lines.append("- [\(statusPart)\(outcomePart)] \(label): \(item.resultPath)")
      } else if !item.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        lines.append("- [\(statusPart)\(outcomePart)] \(label): \(item.message.trimmingCharacters(in: .whitespacesAndNewlines))")
      } else {
        lines.append("- [\(statusPart)\(outcomePart)] \(label)")
      }
    }
    lines.append("Please review all results and continue the task.")
    return lines.joined(separator: "\n")
  }

  static func buildDelivery(
    convId: String,
    source: String,
    messageText: String,
    mentionNames: [String],
    allowBackgroundSwitch: Bool,
    fallbackPrefill: Bool,
    ackedQueued: Bool,
    lastReason: String,
    preregisterStore: McpPreregisterStore
  ) -> SafeTurnDispatcher.DeliveryRequest {
    let effectiveMentions = mentionNames.isEmpty ? [SafeTurnDispatcher.localBridgeMcpName] : mentionNames
    let finalMsg = SafeTurnDispatcher.appendMissingMentions(
      to: messageText,
      mentionNames: effectiveMentions,
      preregisterStore: preregisterStore
    )
    return SafeTurnDispatcher.DeliveryRequest(
      convId: convId,
      source: source,
      messageText: finalMsg,
      mentionNames: effectiveMentions,
      allowBackgroundSwitch: allowBackgroundSwitch,
      fallbackPrefill: fallbackPrefill,
      pulseReason: "gsb_task_done",
      attentionReasonKey: "attention.reason.reattach_draft",
      attentionDetailPrefix: "Subagent wake failed",
      ackedQueued: ackedQueued,
      lastReason: lastReason
    )
  }
}
