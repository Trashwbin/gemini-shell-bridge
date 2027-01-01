using System;

namespace GeminiShellBridge
{
    /// <summary>
    /// Bilingual (ZH/EN) UI Automation anchors for Gemini for Windows (Electron).
    /// Mirrors app/Sources/GeminiLexicon.swift so macOS and Windows stay aligned.
    /// </summary>
    public static class GeminiLexicon
    {
        public static readonly string[] TargetProcessNames = new[]
        {
            "Gemini",
            "Google Gemini"
        };

        public static readonly string[] PromptInputHints = new[]
        {
            "为 Gemini 输入提示",
            "输入提示",
            "Ask Gemini",
            "Enter a prompt",
            "Message Gemini"
        };

        public static readonly string[] SendButtonHints = new[]
        {
            "发送",
            "提交",
            "Send",
            "Submit"
        };

        public static readonly string[] NewChatButtonHints = new[]
        {
            "发起新对话",
            "新对话",
            "开启临时对话",
            "New chat",
            "New conversation"
        };

        public static readonly string[] AllowButtonLabels = new[]
        {
            "允许",
            "始终允许",
            "仅允许一次",
            "批准",
            "运行",
            "Allow",
            "Always allow",
            "Allow once",
            "Approve",
            "Run"
        };

        public static readonly string[] DenyButtonLabels = new[]
        {
            "拒绝",
            "取消",
            "不允许",
            "Deny",
            "Cancel",
            "Decline",
            "Reject"
        };

        public static readonly string[] TrustedServerHints = new[]
        {
            "Gemini Shell Bridge Remote",
            "Gemini Shell Bridge",
            "gemini-shell-bridge",
            "shell.exec",
            "shell.write",
            "system.info"
        };

        public static bool ContainsAny(string haystack, string[] needles)
        {
            if (string.IsNullOrEmpty(haystack) || needles == null)
                return false;
            for (int i = 0; i < needles.Length; i++)
            {
                if (haystack.IndexOf(needles[i], StringComparison.OrdinalIgnoreCase) >= 0)
                    return true;
            }
            return false;
        }

        public static bool EqualsAny(string value, string[] candidates)
        {
            if (string.IsNullOrEmpty(value) || candidates == null)
                return false;
            string trimmed = value.Trim();
            for (int i = 0; i < candidates.Length; i++)
            {
                if (string.Equals(trimmed, candidates[i], StringComparison.OrdinalIgnoreCase))
                    return true;
            }
            return false;
        }
    }
}
