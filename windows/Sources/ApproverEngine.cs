using System;
using System.Collections;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;
using System.Windows.Automation;
using System.Windows.Forms;

namespace GeminiShellBridge
{
    /// <summary>
    /// Single-instance Session-1 UIA Auto-Approver, Empty-Composer MCP/Skill Prefiller,
    /// and Hook Event Bus consumer.
    /// Mirrors app/Sources/ApproverEngine.swift + McpPreregisterStore.swift.
    /// </summary>
    public class ApproverEngine : IDisposable
    {
        public const string MutexName = "Local\\GeminiShellBridge.Approver";
        private static readonly Encoding Utf8NoBom = new UTF8Encoding(false);

        private sealed class PrefillWindowState
        {
            public string ViewKey = "";
            public bool DidPrefill;
            public bool SawUserTextSincePrefill;
            public DateTime LastAttemptUtc = DateTime.MinValue;
        }

        private readonly string _dataDir;
        private readonly string _mediaRoot;
        private readonly string _logPath;
        private readonly object _logLock = new object();
        private readonly object _prefillLock = new object();
        private readonly Dictionary<string, DateTime> _clickCooldown = new Dictionary<string, DateTime>(StringComparer.OrdinalIgnoreCase);
        private readonly Dictionary<string, PrefillWindowState> _prefillState = new Dictionary<string, PrefillWindowState>(StringComparer.OrdinalIgnoreCase);

        private Mutex _mutex;
        private FileStream _lockStream;
        private volatile bool _stopRequested;
        private DateTime _lastHintUtc = DateTime.MinValue;
        private int _approvedCount;
        private int _prefillCount;

        public ApproverEngine(string dataDir, string mediaRoot)
        {
            _dataDir = dataDir;
            _mediaRoot = mediaRoot;
            string envLog = Environment.GetEnvironmentVariable("GSB_LOG_DIR");
            string logDir = !string.IsNullOrEmpty(envLog) ? envLog : Path.Combine(_dataDir, "logs");
            _logPath = Path.Combine(logDir, "approver.log");
        }

        public int ApprovedCount { get { return _approvedCount; } }
        public int PrefillCount { get { return _prefillCount; } }

        public void RefreshPrefillState()
        {
            lock (_prefillLock)
            {
                _prefillState.Clear();
            }
        }

        private void Log(string message)
        {
            string line = string.Format("{0:yyyy-MM-dd HH:mm:ss} {1}", DateTime.Now, message);
            try { Console.WriteLine(line); } catch { }
            lock (_logLock)
            {
                try
                {
                    string dir = Path.GetDirectoryName(_logPath);
                    if (!string.IsNullOrEmpty(dir))
                        Directory.CreateDirectory(dir);
                    File.AppendAllText(_logPath, line + Environment.NewLine, Utf8NoBom);
                }
                catch { }
            }
        }

        public bool AcquireSingleInstance()
        {
            bool createdNew = false;
            _mutex = new Mutex(true, MutexName, out createdNew);
            if (!createdNew)
            {
                _mutex.Dispose();
                _mutex = null;
                return false;
            }

            Directory.CreateDirectory(_dataDir);
            string lockPath = Path.Combine(_dataDir, "approver.lock");
            try
            {
                _lockStream = new FileStream(lockPath, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.Read);
                _lockStream.SetLength(0);
                byte[] pidBytes = Utf8NoBom.GetBytes(Process.GetCurrentProcess().Id.ToString() + "\n");
                _lockStream.Write(pidBytes, 0, pidBytes.Length);
                _lockStream.Flush();
            }
            catch
            {
            }
            Log(string.Format("[approver] started pid={0} session={1}", Process.GetCurrentProcess().Id, UiaSupport.CurrentSessionId()));
            return true;
        }

        public void RequestStop()
        {
            _stopRequested = true;
        }

        private Dictionary<string, object> LoadJson(string fileName)
        {
            string path = Path.Combine(_dataDir, fileName);
            if (!File.Exists(path))
                return null;
            try
            {
                var ser = new JavaScriptSerializer();
                return ser.Deserialize<Dictionary<string, object>>(File.ReadAllText(path, Encoding.UTF8));
            }
            catch
            {
                return null;
            }
        }

        private static string CleanMcpName(string raw)
        {
            string s = (raw ?? "").Trim();
            while (s.StartsWith("@", StringComparison.Ordinal))
                s = s.Substring(1).Trim();
            return s;
        }

        private string ReadInstalledSkillName()
        {
            var st = LoadJson("gemini-skill-state.json");
            if (st == null)
                return null;
            bool installed = false;
            if (st.ContainsKey("installed") && st["installed"] != null)
                installed = Convert.ToBoolean(st["installed"]);
            else if ((st.ContainsKey("content_sha") && !string.IsNullOrEmpty(Convert.ToString(st["content_sha"]))) ||
                     (st.ContainsKey("sha256") && !string.IsNullOrEmpty(Convert.ToString(st["sha256"]))))
                installed = true;
            if (!installed)
                return null;
            string name = st.ContainsKey("name") ? CleanMcpName(Convert.ToString(st["name"])) : "gsb";
            return string.IsNullOrEmpty(name) ? "gsb" : name;
        }

        private bool ReadPreregisterConfig(out bool enabled, out string mode, out string activeSuffix)
        {
            enabled = true;
            mode = "smart";
            activeSuffix = "";

            var cfg = LoadJson("mcp-preregister.json");
            if (cfg == null)
                return false;

            if (cfg.ContainsKey("enabled") && cfg["enabled"] != null)
                enabled = Convert.ToBoolean(cfg["enabled"]);
            if (!enabled)
                return true;

            if (cfg.ContainsKey("mode") && cfg["mode"] != null)
            {
                string m = Convert.ToString(cfg["mode"]);
                if (string.Equals(m, "always", StringComparison.OrdinalIgnoreCase))
                    mode = "always";
            }

            bool prefillSkill = true;
            if (cfg.ContainsKey("prefill_shell_skill") && cfg["prefill_shell_skill"] != null)
                prefillSkill = Convert.ToBoolean(cfg["prefill_shell_skill"]);
            else if (cfg.ContainsKey("prefillShellSkill") && cfg["prefillShellSkill"] != null)
                prefillSkill = Convert.ToBoolean(cfg["prefillShellSkill"]);

            var tokens = new List<string>();
            var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

            if (cfg.ContainsKey("mcps") && cfg["mcps"] is IEnumerable)
            {
                foreach (object item in (IEnumerable)cfg["mcps"])
                {
                    if (item is string)
                    {
                        string clean = CleanMcpName((string)item);
                        if (!string.IsNullOrEmpty(clean) && seen.Add(clean))
                            tokens.Add("@" + clean);
                    }
                    else if (item is Dictionary<string, object>)
                    {
                        var d = (Dictionary<string, object>)item;
                        bool itemOn = !d.ContainsKey("enabled") || d["enabled"] == null || Convert.ToBoolean(d["enabled"]);
                        if (!itemOn) continue;
                        string clean = d.ContainsKey("name") ? CleanMcpName(Convert.ToString(d["name"])) : "";
                        if (!string.IsNullOrEmpty(clean) && seen.Add(clean))
                            tokens.Add("@" + clean);
                    }
                }
            }

            if (prefillSkill)
            {
                string skillName = ReadInstalledSkillName();
                if (!string.IsNullOrEmpty(skillName) && seen.Add(skillName))
                    tokens.Add("@" + skillName);
            }

            if (tokens.Count > 0)
                activeSuffix = " " + string.Join(" ", tokens.ToArray());

            return true;
        }

        private bool IsOnCooldown(string key)
        {
            DateTime now = DateTime.UtcNow;
            DateTime prev;
            if (_clickCooldown.TryGetValue(key, out prev) && (now - prev).TotalSeconds < 8.0)
                return true;
            _clickCooldown[key] = now;
            if (_clickCooldown.Count > 64)
                _clickCooldown.Clear();
            return false;
        }

        public int RunOnce()
        {
            if (GeminiSyncer.IsBusy)
                return 0;

            int actions = 0;
            List<AutomationElement> windows = UiaSupport.FindGeminiWindows();
            for (int i = 0; i < windows.Count; i++)
            {
                ConsentMatch match = ConsentMatcher.FindPendingConsent(windows[i], 2400);
                if (match != null && !IsOnCooldown(match.dedupKey))
                {
                    if (UiaSupport.TryInvoke(match.allowButton))
                    {
                        _approvedCount++;
                        actions++;
                        Log(string.Format("[approver] approved '{0}' (context: {1})", match.buttonLabel, match.matchedHint));
                    }
                    else
                    {
                        Log(string.Format("[approver] invoke failed for '{0}' (context: {1})", match.buttonLabel, match.matchedHint));
                    }
                }
                else
                {
                    if (MaybePrefillComposer(windows[i], i))
                        actions++;
                }
            }
            actions += ProcessPendingHooks(windows);
            return actions;
        }

        private static bool IsOnCustomizeOrModal(AutomationElement doc)
        {
            if (doc == null) return true;
            AutomationElement hit = UiaSupport.FindFirstMatching(doc, delegate(AutomationElement el)
            {
                try
                {
                    ControlType ct = el.Current.ControlType;
                    if (ct == ControlType.Window)
                    {
                        string wn = (el.Current.Name ?? "").Trim();
                        return !string.IsNullOrEmpty(wn);
                    }
                    if (ct == ControlType.TabItem && !el.Current.IsOffscreen)
                    {
                        string tn = (el.Current.Name ?? "").Trim();
                        return string.Equals(tn, "Skill", StringComparison.OrdinalIgnoreCase) ||
                               string.Equals(tn, "关联应用", StringComparison.Ordinal) ||
                               string.Equals(tn, "Connected apps", StringComparison.OrdinalIgnoreCase);
                    }
                    if (ct == ControlType.Group)
                    {
                        string gn = (el.Current.Name ?? "").Trim();
                        return string.Equals(gn, "Skill editor", StringComparison.OrdinalIgnoreCase);
                    }
                }
                catch { }
                return false;
            }, 350);
            return hit != null;
        }

        private static AutomationElement FindChatComposer(AutomationElement doc)
        {
            if (doc == null) return null;
            return UiaSupport.FindFirstMatching(doc, delegate(AutomationElement el)
            {
                try
                {
                    if (el.Current.IsOffscreen || !el.Current.IsEnabled)
                        return false;
                    ControlType ct = el.Current.ControlType;
                    if (ct != ControlType.Edit && ct != ControlType.Document)
                        return false;
                    string name = (el.Current.Name ?? "").Trim();
                    return GeminiLexicon.ContainsAny(name, GeminiLexicon.PromptInputHints);
                }
                catch { return false; }
            }, 700);
        }

        private static bool IsNewChatWindow(AutomationElement win, AutomationElement doc)
        {
            string title = "";
            try { title = (win.Current.Name ?? "").Trim(); } catch { }
            if (string.IsNullOrEmpty(title) ||
                string.Equals(title, "Gemini", StringComparison.OrdinalIgnoreCase) ||
                string.Equals(title, "Google Gemini", StringComparison.OrdinalIgnoreCase) ||
                title.IndexOf("新对话", StringComparison.Ordinal) >= 0 ||
                title.IndexOf("New chat", StringComparison.OrdinalIgnoreCase) >= 0)
            {
                return true;
            }
            // Also check if a greeting prompt / empty state is visible
            AutomationElement greeting = UiaSupport.FindFirstMatching(doc, delegate(AutomationElement el)
            {
                try
                {
                    if (el.Current.ControlType != ControlType.Text || el.Current.IsOffscreen)
                        return false;
                    string n = (el.Current.Name ?? "").Trim();
                    return n.StartsWith("你好", StringComparison.Ordinal) ||
                           n.StartsWith("Hello", StringComparison.OrdinalIgnoreCase) ||
                           n.IndexOf("需要我帮", StringComparison.Ordinal) >= 0 ||
                           n.IndexOf("How can I help", StringComparison.OrdinalIgnoreCase) >= 0;
                }
                catch { return false; }
            }, 350);
            return greeting != null;
        }

        private static readonly HashSet<string> ComposerPlaceholders = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
        {
            "描述任务", "问问 Gemini", "为 Gemini 输入提示", "输入提示", "输入消息", "开始输入",
            "Describe a task", "Ask Gemini", "Enter a prompt for Gemini", "Enter a prompt here", "Type a prompt", "Message Gemini"
        };

        private static string NormalizeComposerText(string raw)
        {
            if (string.IsNullOrEmpty(raw))
                return "";
            return raw.Replace("\u200B", "").Replace("\uFEFF", "").Replace("\u00A0", " ").Trim();
        }

        private static bool IsComposerEffectivelyEmpty(string raw)
        {
            string s = NormalizeComposerText(raw);
            if (string.IsNullOrEmpty(s))
                return true;
            return ComposerPlaceholders.Contains(s);
        }

        private static string CollapseSpaces(string raw)
        {
            string s = NormalizeComposerText(raw);
            if (string.IsNullOrEmpty(s))
                return "";
            var sb = new StringBuilder(s.Length);
            bool prevSpace = false;
            for (int i = 0; i < s.Length; i++)
            {
                char c = s[i];
                if (char.IsWhiteSpace(c))
                {
                    if (!prevSpace)
                    {
                        sb.Append(' ');
                        prevSpace = true;
                    }
                }
                else
                {
                    sb.Append(c);
                    prevSpace = false;
                }
            }
            return sb.ToString().Trim();
        }

        private static bool IsOnlyPrefillContent(string normalizedVal, string normalizedTarget)
        {
            if (string.IsNullOrEmpty(normalizedVal))
                return true;
            if (string.Equals(normalizedVal, normalizedTarget, StringComparison.OrdinalIgnoreCase))
                return true;

            // Strip '@' and collapse spaces so rich-text mention chips or partial deletions match
            string cleanVal = CollapseSpaces(normalizedVal.Replace("@", " "));
            string cleanTarget = CollapseSpaces(normalizedTarget.Replace("@", " "));
            if (string.IsNullOrEmpty(cleanVal))
                return true;
            if (cleanTarget.IndexOf(cleanVal, StringComparison.OrdinalIgnoreCase) >= 0)
                return true;

            // Also handle doubled/repeated prefill or reordered mention chips:
            // every space-separated token in composer must exist in target.
            var targetWords = new HashSet<string>(
                cleanTarget.Split(new[] { ' ' }, StringSplitOptions.RemoveEmptyEntries),
                StringComparer.OrdinalIgnoreCase);
            string[] valWords = cleanVal.Split(new[] { ' ' }, StringSplitOptions.RemoveEmptyEntries);
            for (int i = 0; i < valWords.Length; i++)
            {
                if (!targetWords.Contains(valWords[i]))
                    return false;
            }
            return valWords.Length > 0;
        }

        private static readonly HashSet<string> AskModePlaceholders = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
        {
            "问问 Gemini", "Ask Gemini"
        };

        private static readonly HashSet<string> TaskModePlaceholders = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
        {
            "描述任务", "Describe a task"
        };

        private static bool IsModeButtonSelected(AutomationElement el)
        {
            if (el == null) return false;
            try
            {
                object pat;
                if (el.TryGetCurrentPattern(TogglePattern.Pattern, out pat))
                {
                    if (((TogglePattern)pat).Current.ToggleState == ToggleState.On)
                        return true;
                }
            }
            catch { }
            try
            {
                object pat;
                if (el.TryGetCurrentPattern(SelectionItemPattern.Pattern, out pat))
                {
                    if (((SelectionItemPattern)pat).Current.IsSelected)
                        return true;
                }
            }
            catch { }
            try
            {
                string cls = el.Current.ClassName ?? "";
                if (cls.IndexOf("selected", StringComparison.OrdinalIgnoreCase) >= 0 ||
                    cls.IndexOf("active", StringComparison.OrdinalIgnoreCase) >= 0 ||
                    cls.IndexOf("checked", StringComparison.OrdinalIgnoreCase) >= 0)
                    return true;
            }
            catch { }
            try
            {
                AutomationElement parent = TreeWalker.ControlViewWalker.GetParent(el);
                if (parent != null)
                {
                    string pcls = parent.Current.ClassName ?? "";
                    if (pcls.IndexOf("selected", StringComparison.OrdinalIgnoreCase) >= 0 ||
                        pcls.IndexOf("active", StringComparison.OrdinalIgnoreCase) >= 0 ||
                        pcls.IndexOf("checked", StringComparison.OrdinalIgnoreCase) >= 0)
                        return true;
                }
            }
            catch { }
            return false;
        }

        private static bool IsTaskModeSelected(AutomationElement doc, string normalizedComposerText)
        {
            if (AskModePlaceholders.Contains(normalizedComposerText))
                return false;
            if (TaskModePlaceholders.Contains(normalizedComposerText))
                return true;

            if (doc == null)
                return true;

            bool sawAsk = false;
            bool askSelected = false;
            bool sawTask = false;
            bool taskSelected = false;

            UiaSupport.FindFirstMatching(doc, delegate(AutomationElement el)
            {
                try
                {
                    if (el.Current.IsOffscreen)
                        return false;
                    ControlType ct = el.Current.ControlType;
                    if (ct != ControlType.Button && ct != ControlType.RadioButton && ct != ControlType.TabItem)
                        return false;
                    string n = (el.Current.Name ?? "").Trim();
                    if (string.Equals(n, "对话", StringComparison.Ordinal) ||
                        string.Equals(n, "Ask", StringComparison.OrdinalIgnoreCase) ||
                        string.Equals(n, "Chat", StringComparison.OrdinalIgnoreCase))
                    {
                        sawAsk = true;
                        if (IsModeButtonSelected(el))
                            askSelected = true;
                    }
                    else if (string.Equals(n, "任务", StringComparison.Ordinal) ||
                             string.Equals(n, "Task", StringComparison.OrdinalIgnoreCase) ||
                             string.Equals(n, "Tasks", StringComparison.OrdinalIgnoreCase) ||
                             string.Equals(n, "Assign", StringComparison.OrdinalIgnoreCase))
                    {
                        sawTask = true;
                        if (IsModeButtonSelected(el))
                            taskSelected = true;
                    }
                    if (sawAsk && sawTask)
                        return true;
                }
                catch { }
                return false;
            }, 600);

            if (askSelected)
                return false;
            if (sawTask && !taskSelected)
                return false;
            return true;
        }

        private bool MaybePrefillComposer(AutomationElement win, int winIdx)
        {
            if (win == null || GeminiSyncer.IsBusy)
                return false;

            bool enabled;
            string mode;
            string targetSuffix;
            ReadPreregisterConfig(out enabled, out mode, out targetSuffix);
            if (!enabled || string.IsNullOrEmpty(targetSuffix))
                return false;

            string trimmedTarget = CollapseSpaces(targetSuffix);
            AutomationElement doc = UiaSupport.FindGeminiDocument(win);
            if (doc == null || IsOnCustomizeOrModal(doc))
                return false;

            AutomationElement composer = FindChatComposer(doc);
            if (composer == null)
                return false;

            bool isNewChat = IsNewChatWindow(win, doc);
            string winTitle = "";
            try { winTitle = (win.Current.Name ?? "").Trim(); } catch { }

            if (mode == "smart" && !isNewChat)
                return false;
            if (winTitle.IndexOf("[gsb", StringComparison.OrdinalIgnoreCase) >= 0)
                return false;

            string currentVal = UiaSupport.GetElementText(composer);
            string trimmedVal = CollapseSpaces(currentVal);

            // Mirror macOS ApproverEngine.isTaskModeSelected: never prefill Ask / 对话 mode on new chats.
            if (isNewChat && !IsTaskModeSelected(doc, trimmedVal))
                return false;

            string viewKey = isNewChat ? "new_chat" : (string.IsNullOrEmpty(winTitle) ? ("win_" + winIdx) : ("title:" + winTitle));
            int pid = 0;
            try { pid = win.Current.ProcessId; } catch { }
            string winKey = pid + "|" + winIdx;

            bool composerEmpty = IsComposerEffectivelyEmpty(trimmedVal);

            DateTime now = DateTime.UtcNow;
            lock (_prefillLock)
            {
                PrefillWindowState st;
                if (!_prefillState.TryGetValue(winKey, out st) || st.ViewKey != viewKey)
                {
                    st = new PrefillWindowState { ViewKey = viewKey };
                    _prefillState[winKey] = st;
                }

                if (!composerEmpty)
                {
                    st.DidPrefill = true;
                    if (!IsOnlyPrefillContent(trimmedVal, trimmedTarget))
                    {
                        // User typed real non-prefill text; once composer clears again (after send), allow re-prefill.
                        st.SawUserTextSincePrefill = true;
                    }
                    return false;
                }

                // Composer is empty: respect intentional manual clear until chat switch or next real user message.
                if (st.DidPrefill && !st.SawUserTextSincePrefill)
                    return false;

                if ((now - st.LastAttemptUtc).TotalSeconds < 2.5)
                    return false;
                st.LastAttemptUtc = now;
            }

            bool wrote = false;
            string method = "";
            bool isFg = UiaSupport.IsWindowForeground(win);
            try
            {
                object valObj;
                if (composer.TryGetCurrentPattern(ValuePattern.Pattern, out valObj))
                {
                    var vp = (ValuePattern)valObj;
                    if (!vp.Current.IsReadOnly)
                    {
                        vp.SetValue(targetSuffix);
                        Thread.Sleep(180);
                        string readBack = CollapseSpaces(UiaSupport.GetElementText(composer));
                        if (!IsComposerEffectivelyEmpty(readBack))
                        {
                            wrote = true;
                            method = "uia";
                        }
                    }
                }
            }
            catch { }

            if (!wrote && isFg)
            {
                // Re-check composer is STILL effectively empty before pasting so we never double-insert.
                string beforePaste = CollapseSpaces(UiaSupport.GetElementText(composer));
                if (!IsComposerEffectivelyEmpty(beforePaste))
                {
                    wrote = true;
                    method = "uia-late";
                }
                else
                {
                    string prevClip = UiaSupport.GetClipboardTextSta();
                    try
                    {
                        composer.SetFocus();
                        Thread.Sleep(60);
                        UiaSupport.SetClipboardTextSta(targetSuffix);
                        Thread.Sleep(30);
                        SendKeys.SendWait("^v");
                        Thread.Sleep(160);
                        string readBack = CollapseSpaces(UiaSupport.GetElementText(composer));
                        if (!IsComposerEffectivelyEmpty(readBack))
                        {
                            wrote = true;
                            method = "paste";
                        }
                    }
                    catch { }
                    finally
                    {
                        if (prevClip != null)
                            UiaSupport.SetClipboardTextSta(prevClip);
                    }
                }
            }

            if (wrote)
            {
                if (isFg)
                {
                    try
                    {
                        composer.SetFocus();
                        Thread.Sleep(25);
                        SendKeys.SendWait("^{HOME}");
                    }
                    catch { }
                }

                lock (_prefillLock)
                {
                    PrefillWindowState st;
                    if (_prefillState.TryGetValue(winKey, out st) && st.ViewKey == viewKey)
                    {
                        st.DidPrefill = true;
                        st.SawUserTextSincePrefill = false;
                    }
                    _prefillCount++;
                }
                Log(string.Format("[prefill #{0}] pid={1} mode={2} view={3} via={4} caret=0 text=[{5}]", _prefillCount, pid, mode, viewKey, method, targetSuffix));
                return true;
            }

            return false;
        }

        private int ProcessPendingHooks(List<AutomationElement> windows)
        {
            var hc = LoadJson("hooks-config.json");
            if (hc != null && hc.ContainsKey("hooksEnabled") && !Convert.ToBoolean(hc["hooksEnabled"]))
                return 0;

            bool wakeEnabled = hc == null || !hc.ContainsKey("wakeEnabled") || Convert.ToBoolean(hc["wakeEnabled"]);
            bool reattachEnabled = hc == null || !hc.ContainsKey("reattachEnabled") || Convert.ToBoolean(hc["reattachEnabled"]);

            string pendingDir = Path.Combine(_mediaRoot, "hooks", "pending");
            string resultsDir = Path.Combine(_mediaRoot, "hooks", "results");
            if (!Directory.Exists(pendingDir))
                return 0;

            Directory.CreateDirectory(resultsDir);
            string[] files = Directory.GetFiles(pendingDir, "*.json");
            int handled = 0;
            var serializer = new JavaScriptSerializer();

            for (int i = 0; i < files.Length; i++)
            {
                string path = files[i];
                try
                {
                    string raw = File.ReadAllText(path, Encoding.UTF8);
                    var doc = serializer.Deserialize<Dictionary<string, object>>(raw);
                    string reqId = doc != null && doc.ContainsKey("req_id") ? Convert.ToString(doc["req_id"]) : Path.GetFileNameWithoutExtension(path);
                    string kind = doc != null && doc.ContainsKey("kind") ? Convert.ToString(doc["kind"]) : "";
                    string message = doc != null && doc.ContainsKey("message") ? Convert.ToString(doc["message"]) : "";

                    bool ok = false;
                    string reason = "no_gemini_window";
                    if (kind == "wake")
                    {
                        if (!wakeEnabled)
                        {
                            reason = "wake_disabled";
                        }
                        else if (windows.Count > 0 && !string.IsNullOrEmpty(message))
                        {
                            ok = UiaSupport.SendPromptToWindow(windows[0], message, false);
                            reason = ok ? "delivered" : "prompt_input_not_found";
                        }
                    }
                    else if (kind == "compaction_reattach")
                    {
                        if (!reattachEnabled)
                        {
                            reason = "reattach_disabled";
                        }
                        else if (windows.Count > 0)
                        {
                            bool preEn;
                            string preMode;
                            string preSuffix;
                            ReadPreregisterConfig(out preEn, out preMode, out preSuffix);
                            string mentionTail = !string.IsNullOrEmpty(preSuffix) ? preSuffix : " @Gemini Shell Bridge Remote @gsb";
                            ok = UiaSupport.SendPromptToWindow(windows[0], "Continue previous task (MCP re-attached)." + mentionTail, false);
                            reason = ok ? "sent" : "prompt_input_not_found";
                        }
                    }

                    Log(string.Format("[hook] kind={0} req={1} ok={2} reason={3}", kind, reqId, ok, reason));
                    var receipt = new Dictionary<string, object>();
                    receipt["req_id"] = reqId;
                    receipt["status"] = ok ? "ok" : "failed";
                    receipt["reason"] = reason;
                    receipt["ts"] = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
                    string resPath = Path.Combine(resultsDir, reqId + ".json");
                    File.WriteAllText(resPath, serializer.Serialize(receipt), Utf8NoBom);
                    File.Delete(path);
                    handled++;
                }
                catch (Exception ex)
                {
                    Log("[hook] error processing " + Path.GetFileName(path) + ": " + ex.Message);
                }
            }
            return handled;
        }

        public void RunLoop()
        {
            string hintFile = Path.Combine(_dataDir, "remote-approval-hint");
            while (!_stopRequested)
            {
                try
                {
                    bool fastWake = false;
                    if (File.Exists(hintFile))
                    {
                        DateTime mtime = File.GetLastWriteTimeUtc(hintFile);
                        if (mtime > _lastHintUtc)
                        {
                            _lastHintUtc = mtime;
                            fastWake = true;
                            Log("[approver] remote approval hint detected, fast-polling");
                        }
                    }
                    RunOnce();
                    Thread.Sleep(fastWake ? 250 : 900);
                }
                catch (Exception ex)
                {
                    Log("[approver] loop error: " + ex.Message);
                    Thread.Sleep(1000);
                }
            }
            Log("[approver] stopped");
        }

        public void Dispose()
        {
            try
            {
                if (_lockStream != null)
                {
                    _lockStream.Dispose();
                    _lockStream = null;
                }
            }
            catch { }
            try
            {
                if (_mutex != null)
                {
                    _mutex.ReleaseMutex();
                    _mutex.Dispose();
                    _mutex = null;
                }
            }
            catch { }
        }
    }
}
