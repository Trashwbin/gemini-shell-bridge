using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Text;

namespace GeminiShellBridge
{
    /// <summary>
    /// Single-source localization loader that parses macOS Localizable.strings
    /// (app/Resources/{zh-Hans,en}.lproj/Localizable.strings) directly, with
    /// minimal Windows platform token substitutions.
    /// </summary>
    public static class L10nLoader
    {
        public static string ResolveEffectiveLanguage(string prefLang)
        {
            string norm = (prefLang ?? "system").Trim();
            if (string.Equals(norm, "zh-Hans", StringComparison.OrdinalIgnoreCase) ||
                string.Equals(norm, "zh", StringComparison.OrdinalIgnoreCase) ||
                string.Equals(norm, "zh-CN", StringComparison.OrdinalIgnoreCase))
            {
                return "zh-Hans";
            }
            if (string.Equals(norm, "en", StringComparison.OrdinalIgnoreCase) ||
                norm.StartsWith("en-", StringComparison.OrdinalIgnoreCase))
            {
                return "en";
            }
            try
            {
                string uiLang = CultureInfo.CurrentUICulture.Name ?? "";
                if (uiLang.StartsWith("zh", StringComparison.OrdinalIgnoreCase))
                    return "zh-Hans";
            }
            catch { }
            return "en";
        }

        public static Dictionary<string, string> LoadStrings(string repoRoot, string prefLang, out string effectiveLang)
        {
            effectiveLang = ResolveEffectiveLanguage(prefLang);
            var fallback = ParseStringsFile(FindStringsPath(repoRoot, "zh-Hans"));
            if (effectiveLang == "zh-Hans")
            {
                ApplyWindowsOverrides(fallback, "zh-Hans");
                return fallback;
            }

            var target = ParseStringsFile(FindStringsPath(repoRoot, effectiveLang));
            foreach (var kv in fallback)
            {
                if (!target.ContainsKey(kv.Key))
                    target[kv.Key] = kv.Value;
            }
            ApplyWindowsOverrides(target, effectiveLang);
            return target;
        }

        private static string FindStringsPath(string repoRoot, string lang)
        {
            string folder = lang + ".lproj";
            string[] candidates = new[]
            {
                Path.Combine(repoRoot ?? "", "app", "Resources", folder, "Localizable.strings"),
                Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "app", "Resources", folder, "Localizable.strings"),
                Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "..", "..", "app", "Resources", folder, "Localizable.strings"),
                Path.Combine(repoRoot ?? "", "windows", "Resources", folder, "Localizable.strings")
            };
            for (int i = 0; i < candidates.Length; i++)
            {
                try
                {
                    string full = Path.GetFullPath(candidates[i]);
                    if (File.Exists(full))
                        return full;
                }
                catch { }
            }
            return null;
        }

        private static Dictionary<string, string> ParseStringsFile(string path)
        {
            var dict = new Dictionary<string, string>(StringComparer.Ordinal);
            if (string.IsNullOrEmpty(path) || !File.Exists(path))
                return dict;

            string text = File.ReadAllText(path, Encoding.UTF8);
            int i = 0;
            int n = text.Length;
            while (i < n)
            {
                SkipWhitespaceAndComments(text, ref i);
                if (i >= n)
                    break;
                if (text[i] != '"')
                {
                    i++;
                    continue;
                }
                string key = ReadQuotedString(text, ref i);
                SkipWhitespaceAndComments(text, ref i);
                if (i < n && text[i] == '=')
                {
                    i++;
                    SkipWhitespaceAndComments(text, ref i);
                    if (i < n && text[i] == '"')
                    {
                        string val = ReadQuotedString(text, ref i);
                        if (!string.IsNullOrEmpty(key))
                            dict[key] = val;
                    }
                }
                while (i < n && text[i] != ';' && text[i] != '\n')
                    i++;
                if (i < n && text[i] == ';')
                    i++;
            }
            return dict;
        }

        private static void SkipWhitespaceAndComments(string s, ref int i)
        {
            int n = s.Length;
            while (i < n)
            {
                char c = s[i];
                if (char.IsWhiteSpace(c))
                {
                    i++;
                    continue;
                }
                if (c == '/' && i + 1 < n && s[i + 1] == '*')
                {
                    i += 2;
                    while (i + 1 < n && !(s[i] == '*' && s[i + 1] == '/'))
                        i++;
                    if (i + 1 < n)
                        i += 2;
                    continue;
                }
                if (c == '/' && i + 1 < n && s[i + 1] == '/')
                {
                    i += 2;
                    while (i < n && s[i] != '\n')
                        i++;
                    continue;
                }
                break;
            }
        }

        private static string ReadQuotedString(string s, ref int i)
        {
            var sb = new StringBuilder();
            int n = s.Length;
            if (i < n && s[i] == '"')
                i++;
            while (i < n)
            {
                char c = s[i++];
                if (c == '"')
                    break;
                if (c == '\\' && i < n)
                {
                    char esc = s[i++];
                    switch (esc)
                    {
                        case 'n': sb.Append('\n'); break;
                        case 'r': sb.Append('\r'); break;
                        case 't': sb.Append('\t'); break;
                        case '"': sb.Append('"'); break;
                        case '\\': sb.Append('\\'); break;
                        default: sb.Append(esc); break;
                    }
                }
                else
                {
                    sb.Append(c);
                }
            }
            return sb.ToString();
        }

        private static void ApplyWindowsOverrides(Dictionary<string, string> dict, string lang)
        {
            var keys = new List<string>(dict.Keys);
            for (int i = 0; i < keys.Count; i++)
            {
                string k = keys[i];
                string v = dict[k];
                if (string.IsNullOrEmpty(v))
                    continue;

                if (lang == "zh-Hans")
                {
                    v = v.Replace("保持 Mac 唤醒", "保持 Windows 唤醒")
                         .Replace("在访达中显示", "在资源管理器中显示")
                         .Replace("访达", "资源管理器")
                         .Replace("brew install cloudflared", "winget install --id Cloudflare.cloudflared -e")
                         .Replace("Homebrew", "winget")
                         .Replace("~/.local/bin/gsb", "src\\cli.py");
                }
                else
                {
                    v = v.Replace("Keep Mac awake", "Keep Windows awake")
                         .Replace("Reveal Skill Folder in Finder", "Show Skill Folder in Explorer")
                         .Replace("in Finder", "in Explorer")
                         .Replace("brew install cloudflared", "winget install --id Cloudflare.cloudflared -e")
                         .Replace("Homebrew", "winget")
                         .Replace("~/.local/bin/gsb", "src\\cli.py");
                }
                dict[k] = v;
            }
        }
    }
}
