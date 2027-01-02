using System;
using System.Collections.Generic;
using System.IO;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;
using System.Windows.Automation;
using System.Windows.Forms;

namespace GeminiShellBridge
{
    /// <summary>
    /// Windows UI Automation sync engine mirroring macOS GeminiSkillSyncer.swift
    /// and RemoteMcpSyncer.swift:
    /// - Local SHA-256 skill sync state tracking (gemini-skill-state.json)
    /// - Automated Skill sync to Gemini Desktop ("自定义 -> Skill")
    /// - Automated Remote MCP sync & discovery ("自定义 -> 关联应用")
    /// </summary>
    public static class GeminiSyncer
    {
        private static readonly object _syncLock = new object();
        private static volatile bool _busy;
        private static readonly Encoding Utf8NoBom = new UTF8Encoding(false);

        private static readonly string[] CustomizeHints = new[]
        {
            "自定义", "Customize", "Personalize", "设置和帮助", "Settings & help"
        };

        private static readonly string[] SkillsTabHints = new[]
        {
            "Skill", "Skills", "技能"
        };

        private static readonly string[] ConnectedAppsHints = new[]
        {
            "关联应用", "已关联的应用", "Connected apps", "Apps", "Extensions", "MCP"
        };

        private static readonly string[] CreateSkillHints = new[]
        {
            "创建", "新建", "Create", "New skill", "Add skill"
        };

        private static readonly string[] ManualCreateHints = new[]
        {
            "手动创建", "Create manually", "Manual"
        };

        private static readonly string[] SaveButtonHints = new[]
        {
            "保存", "Save", "更新", "Update", "完成", "Done"
        };

        private static readonly string[] MoreOptionsHints = new[]
        {
            "更多选项", "More options", "More"
        };

        private static readonly string[] OpenSidebarHints = new[]
        {
            "打开边栏", "显示边栏", "Open sidebar", "Expand menu"
        };

        private static readonly string[] AddMcpButtonHints = new[]
        {
            "创建自定义应用", "Create custom app", "添加自定义", "添加 MCP", "连接 MCP", "Add custom", "Add MCP", "Connect MCP"
        };

        private static readonly string[] RemoteTabHints = new[]
        {
            "远端", "远程", "Remote", "URL", "SSE", "HTTP"
        };

        private static readonly string[] ContinueButtonHints = new[]
        {
            "继续", "下一步", "Continue", "Next"
        };

        private static readonly string[] ConnectButtonHints = new[]
        {
            "连接", "确认", "保存", "Connect", "Confirm", "Save"
        };

        public static Dictionary<string, object> ReadSkillLocalState(string dataDir, string skillPath)
        {
            var result = new Dictionary<string, object>
            {
                { "exists", false },
                { "path", skillPath ?? "" },
                { "name", "gsb" },
                { "sha256", "" },
                { "installed", false },
                { "upToDate", false },
                { "syncedAt", "" }
            };

            if (string.IsNullOrEmpty(skillPath) || !File.Exists(skillPath))
                return result;

            result["exists"] = true;
            try
            {
                byte[] rawBytes = File.ReadAllBytes(skillPath);
                string sha = ComputeSha256Hex(rawBytes);
                result["sha256"] = sha;

                string name, desc, body;
                ParseSkillMarkdown(Encoding.UTF8.GetString(rawBytes), out name, out desc, out body);
                if (!string.IsNullOrEmpty(name))
                    result["name"] = name;

                string statePath = Path.Combine(dataDir, "gemini-skill-state.json");
                if (File.Exists(statePath))
                {
                    var ser = new JavaScriptSerializer();
                    var st = ser.Deserialize<Dictionary<string, object>>(File.ReadAllText(statePath, Encoding.UTF8));
                    if (st != null)
                    {
                        string savedSha = st.ContainsKey("sha256") ? Convert.ToString(st["sha256"]) : "";
                        string savedAt = st.ContainsKey("syncedAt") ? Convert.ToString(st["syncedAt"]) : "";
                        if (!string.IsNullOrEmpty(savedSha))
                        {
                            result["installed"] = true;
                            result["upToDate"] = string.Equals(savedSha, sha, StringComparison.OrdinalIgnoreCase);
                            result["syncedAt"] = savedAt;
                        }
                    }
                }
            }
            catch { }

            return result;
        }

        public static Dictionary<string, object> SyncGeminiSkill(string dataDir, string skillPath)
        {
            if (string.IsNullOrEmpty(skillPath) || !File.Exists(skillPath))
            {
                return ErrorResult("general.skill_missing", "未找到 gsb SKILL.md 文件");
            }

            if (UiaSupport.CurrentSessionId() <= 0)
            {
                return ErrorResult("skill.err.need_ax", "需要交互式桌面会话（Session 1）才能自动接入 Gemini Skill");
            }

            lock (_syncLock)
            {
                if (_busy)
                    return ErrorResult("sync.err.busy", "另一项 UI 同步任务正在运行，请稍后重试");
                _busy = true;
            }

            try
            {
                byte[] rawBytes = File.ReadAllBytes(skillPath);
                string sha = ComputeSha256Hex(rawBytes);
                string name, desc, body;
                ParseSkillMarkdown(Encoding.UTF8.GetString(rawBytes), out name, out desc, out body);
                if (string.IsNullOrEmpty(name))
                    name = "gsb";

                var wins = UiaSupport.FindGeminiWindows();
                if (wins.Count == 0)
                    return ErrorResult("ax.block.not_running", "Gemini 桌面端未运行");

                AutomationElement win = wins[0];
                UiaSupport.FocusWindow(win);
                Thread.Sleep(250);

                AutomationElement doc = UiaSupport.FindGeminiDocument(win);
                if (doc == null)
                    return ErrorResult("skill.err.open_skills", "无法定位 Gemini 文档内容区");

                // Step 1: Open Customize / 自定义 (handles collapsed sidebar & 更多选项 -> 自定义)
                EnsureCustomizeOpen(win);

                // Step 2: Open Skills / Skill tab
                doc = UiaSupport.FindGeminiDocument(win);
                AutomationElement skillsBtn = FindTabByHints(doc, SkillsTabHints, 1200) ?? FindInteractiveByHints(doc, SkillsTabHints, 1200);
                if (skillsBtn == null)
                    return ErrorResult("skill.err.open_skills", "无法打开 Gemini 的「自定义 → Skill」页面");

                UiaSupport.TryInvoke(skillsBtn);
                Thread.Sleep(700);

                // Step 3: Check if existing gsb skill card exists; else click 创建 -> 手动创建
                doc = UiaSupport.FindGeminiDocument(win);
                AutomationElement existingSkill = UiaSupport.FindFirstMatching(doc, delegate(AutomationElement el)
                {
                    try
                    {
                        if (el.Current.IsOffscreen) return false;
                        string n = (el.Current.Name ?? "").Trim();
                        ControlType ct = el.Current.ControlType;
                        bool clickable = ct == ControlType.Button || ct == ControlType.ListItem || ct == ControlType.Hyperlink;
                        return clickable && (string.Equals(n, name, StringComparison.OrdinalIgnoreCase) ||
                                             n.StartsWith(name + ",", StringComparison.OrdinalIgnoreCase) ||
                                             n.StartsWith(name + " ", StringComparison.OrdinalIgnoreCase));
                    }
                    catch { return false; }
                }, 1200);

                if (existingSkill != null)
                {
                    UiaSupport.TryInvoke(existingSkill);
                    Thread.Sleep(500);
                }
                else
                {
                    AutomationElement createBtn = FindInteractiveByHints(doc, CreateSkillHints, 1200);
                    if (createBtn == null)
                        return ErrorResult("skill.err.no_create_btn", "未找到 Skill 页面的「创建」按钮");
                    UiaSupport.TryInvoke(createBtn);
                    Thread.Sleep(450);

                    doc = UiaSupport.FindGeminiDocument(win);
                    AutomationElement manualBtn = FindInteractiveByHints(doc, ManualCreateHints, 800);
                    if (manualBtn != null)
                    {
                        UiaSupport.TryInvoke(manualBtn);
                        Thread.Sleep(500);
                    }
                }

                // Step 4: Locate editor inputs (Name, Description, Instructions)
                doc = UiaSupport.FindGeminiDocument(win);
                var edits = CollectEditableFields(doc, 1400);
                if (edits.Count == 0)
                    return ErrorResult("skill.err.editor_not_ready", "Skill 编辑器未按时加载完成");

                if (edits.Count >= 3)
                {
                    SetElementText(edits[0], name);
                    Thread.Sleep(120);
                    SetElementText(edits[1], desc);
                    Thread.Sleep(120);
                    SetElementText(edits[2], body);
                }
                else if (edits.Count == 2)
                {
                    SetElementText(edits[0], name);
                    Thread.Sleep(120);
                    SetElementText(edits[1], body);
                }
                else
                {
                    SetElementText(edits[0], Encoding.UTF8.GetString(rawBytes));
                }
                Thread.Sleep(300);

                // Step 5: Click Save
                doc = UiaSupport.FindGeminiDocument(win);
                AutomationElement saveBtn = FindInteractiveByHints(doc, SaveButtonHints, 1200);
                if (saveBtn == null || !saveBtn.Current.IsEnabled)
                    return ErrorResult("skill.err.save_disabled", "填入 Skill 内容后「保存」按钮仍不可用");

                UiaSupport.TryInvoke(saveBtn);
                Thread.Sleep(1000);

                string syncedAt = DateTime.UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ");
                SaveSkillLocalState(dataDir, name, sha, syncedAt);

                return new Dictionary<string, object>
                {
                    { "ok", true },
                    { "name", name },
                    { "sha256", sha },
                    { "syncedAt", syncedAt },
                    { "upToDate", true },
                    { "message", "已将终端 Skill 同步到 Gemini 客户端" }
                };
            }
            catch (Exception ex)
            {
                return ErrorResult("skill.err.unknown", ex.Message);
            }
            finally
            {
                _busy = false;
            }
        }

        public static Dictionary<string, object> SyncRemoteMcp(string mcpUrl, string serverName)
        {
            string url = (mcpUrl ?? "").Trim();
            if (!url.StartsWith("https://", StringComparison.OrdinalIgnoreCase))
                return ErrorResult("sync.err.https_required", "远程 MCP 链接必须以 https:// 开头");

            if (UiaSupport.CurrentSessionId() <= 0)
                return ErrorResult("sync.err.need_ax", "需要交互式桌面会话（Session 1）才能同步到 Gemini");

            lock (_syncLock)
            {
                if (_busy)
                    return ErrorResult("sync.err.busy", "另一项 UI 同步任务正在运行，请稍后重试");
                _busy = true;
            }

            try
            {
                var wins = UiaSupport.FindGeminiWindows();
                if (wins.Count == 0)
                    return ErrorResult("ax.block.not_running", "Gemini 桌面端未运行");

                AutomationElement win = wins[0];
                UiaSupport.FocusWindow(win);
                Thread.Sleep(250);

                AutomationElement doc = UiaSupport.FindGeminiDocument(win);
                if (doc == null)
                    return ErrorResult("sync.err.open_customize", "无法定位 Gemini 文档内容区");

                EnsureCustomizeOpen(win);

                doc = UiaSupport.FindGeminiDocument(win);
                AutomationElement appsBtn = FindTabByHints(doc, ConnectedAppsHints, 1200) ?? FindInteractiveByHints(doc, ConnectedAppsHints, 1200);
                if (appsBtn != null)
                {
                    UiaSupport.TryInvoke(appsBtn);
                    Thread.Sleep(700);
                }

                doc = UiaSupport.FindGeminiDocument(win);
                AutomationElement addBtn = FindInteractiveByHints(doc, AddMcpButtonHints, 1200);
                if (addBtn == null)
                    return ErrorResult("sync.err.no_add_btn", "未找到「自定义」添加 MCP 按钮（请先在 Gemini 中打开「自定义 → 关联应用」）");

                UiaSupport.TryInvoke(addBtn);
                Thread.Sleep(600);

                doc = UiaSupport.FindGeminiDocument(win);
                AutomationElement remoteTab = FindInteractiveByHints(doc, RemoteTabHints, 800);
                if (remoteTab != null)
                {
                    UiaSupport.TryInvoke(remoteTab);
                    Thread.Sleep(350);
                }

                doc = UiaSupport.FindGeminiDocument(win);
                var edits = CollectEditableFields(doc, 1000);
                if (edits.Count == 0)
                    return ErrorResult("sync.err.no_url_input", "弹窗中未出现服务器 URL 输入框");

                // Prefer an edit whose name mentions URL/link/server, else first edit
                AutomationElement urlInput = edits[0];
                for (int i = 0; i < edits.Count; i++)
                {
                    string en = "";
                    try { en = edits[i].Current.Name ?? ""; } catch { }
                    if (en.IndexOf("URL", StringComparison.OrdinalIgnoreCase) >= 0 ||
                        en.IndexOf("链接", StringComparison.Ordinal) >= 0 ||
                        en.IndexOf("地址", StringComparison.Ordinal) >= 0 ||
                        en.IndexOf("http", StringComparison.OrdinalIgnoreCase) >= 0)
                    {
                        urlInput = edits[i];
                        break;
                    }
                }

                SetElementText(urlInput, url);
                Thread.Sleep(300);

                doc = UiaSupport.FindGeminiDocument(win);
                AutomationElement contBtn = FindInteractiveByHints(doc, ContinueButtonHints, 1000);
                if (contBtn != null)
                {
                    if (!contBtn.Current.IsEnabled)
                        return ErrorResult("sync.err.continue_disabled", "填入链接后「继续」按钮仍不可用，请检查远程链接是否有效");
                    UiaSupport.TryInvoke(contBtn);
                    Thread.Sleep(1500);
                }

                // Check any consent checkbox if shown, then click Connect/Save
                doc = UiaSupport.FindGeminiDocument(win);
                AutomationElement cb = UiaSupport.FindFirstMatching(doc, delegate(AutomationElement el)
                {
                    try { return el.Current.ControlType == ControlType.CheckBox && el.Current.IsEnabled && !el.Current.IsOffscreen; }
                    catch { return false; }
                }, 800);
                if (cb != null)
                {
                    UiaSupport.TryInvoke(cb);
                    Thread.Sleep(250);
                }

                doc = UiaSupport.FindGeminiDocument(win);
                AutomationElement connectBtn = FindInteractiveByHints(doc, ConnectButtonHints, 1000);
                if (connectBtn != null && connectBtn.Current.IsEnabled)
                {
                    UiaSupport.TryInvoke(connectBtn);
                    Thread.Sleep(1200);
                }

                return new Dictionary<string, object>
                {
                    { "ok", true },
                    { "url", url },
                    { "message", string.Format("已同步 {0} 到 Gemini 桌面端与网页版", string.IsNullOrEmpty(serverName) ? "Gemini Shell Bridge Remote" : serverName) }
                };
            }
            catch (Exception ex)
            {
                return ErrorResult("sync.err.unknown", ex.Message);
            }
            finally
            {
                _busy = false;
            }
        }

        public static Dictionary<string, object> DiscoverRemoteMcps()
        {
            if (UiaSupport.CurrentSessionId() <= 0)
                return ErrorResult("prereg.need_ax_scan", "需要交互式桌面会话（Session 1）才能扫描远端 MCP");

            lock (_syncLock)
            {
                if (_busy)
                    return ErrorResult("sync.err.busy", "另一项 UI 同步任务正在运行，请稍后重试");
                _busy = true;
            }

            try
            {
                var wins = UiaSupport.FindGeminiWindows();
                if (wins.Count == 0)
                    return ErrorResult("ax.block.not_running", "Gemini 桌面端未运行");

                AutomationElement win = wins[0];
                UiaSupport.FocusWindow(win);
                Thread.Sleep(200);

                AutomationElement doc = UiaSupport.FindGeminiDocument(win);
                if (doc == null)
                    return ErrorResult("sync.err.open_customize", "无法定位 Gemini 文档内容区");

                EnsureCustomizeOpen(win);

                doc = UiaSupport.FindGeminiDocument(win);
                AutomationElement appsBtn = FindTabByHints(doc, ConnectedAppsHints, 1200) ?? FindInteractiveByHints(doc, ConnectedAppsHints, 1200);
                if (appsBtn != null)
                {
                    UiaSupport.TryInvoke(appsBtn);
                    Thread.Sleep(700);
                }

                var dumps = UiaSupport.DumpGeminiWindows(1000, 22);
                var discovered = new List<string>();
                var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

                for (int w = 0; w < dumps.Count; w++)
                {
                    var nodes = dumps[w].nodes;
                    for (int i = 0; i < nodes.Count; i++)
                    {
                        var n = nodes[i];
                        if (n == null || n.offscreen)
                            continue;
                        string name = (n.name ?? "").Trim();
                        if (name.Length < 3 || name.Length > 80)
                            continue;
                        if (name.IndexOf("MCP", StringComparison.OrdinalIgnoreCase) >= 0 ||
                            name.IndexOf("Shell Bridge", StringComparison.OrdinalIgnoreCase) >= 0 ||
                            name.IndexOf("Keenable", StringComparison.OrdinalIgnoreCase) >= 0 ||
                            name.IndexOf("Remote", StringComparison.OrdinalIgnoreCase) >= 0)
                        {
                            if (seen.Add(name))
                                discovered.Add(name);
                        }
                    }
                }

                return new Dictionary<string, object>
                {
                    { "ok", true },
                    { "mcps", discovered },
                    { "count", discovered.Count },
                    { "message", string.Format("发现 {0} 个远端 MCP", discovered.Count) }
                };
            }
            catch (Exception ex)
            {
                return ErrorResult("prereg.scan_failed", ex.Message);
            }
            finally
            {
                _busy = false;
            }
        }

        private static bool EnsureCustomizeOpen(AutomationElement win)
        {
            AutomationElement doc = UiaSupport.FindGeminiDocument(win);
            if (doc == null)
                return false;

            // Already on Customize page if Skill or Connected Apps TabItem is visible
            if (FindTabByHints(doc, SkillsTabHints, 800) != null || FindTabByHints(doc, ConnectedAppsHints, 800) != null)
                return true;

            // Expand sidebar if collapsed
            AutomationElement openSidebar = FindInteractiveByHints(doc, OpenSidebarHints, 800);
            if (openSidebar != null)
            {
                UiaSupport.TryInvoke(openSidebar);
                Thread.Sleep(400);
                doc = UiaSupport.FindGeminiDocument(win);
            }

            // Direct Customize button or nested inside "更多选项" / "More options" menu
            AutomationElement custBtn = FindExactInteractive(doc, new[] { "自定义", "Customize" }, 1200);
            if (custBtn == null)
            {
                AutomationElement moreBtn = FindExactInteractive(doc, MoreOptionsHints, 1200);
                if (moreBtn != null)
                {
                    UiaSupport.TryInvoke(moreBtn);
                    Thread.Sleep(500);
                    doc = UiaSupport.FindGeminiDocument(win);
                    custBtn = FindExactInteractive(doc, new[] { "自定义", "Customize" }, 1200);
                }
            }

            if (custBtn == null)
                return false;

            UiaSupport.TryInvoke(custBtn);
            for (int i = 0; i < 12; i++)
            {
                Thread.Sleep(250);
                doc = UiaSupport.FindGeminiDocument(win);
                if (FindTabByHints(doc, SkillsTabHints, 800) != null || FindTabByHints(doc, ConnectedAppsHints, 800) != null)
                    return true;
            }
            return false;
        }

        private static AutomationElement FindTabByHints(AutomationElement root, string[] hints, int maxNodes)
        {
            return UiaSupport.FindFirstMatching(root, delegate(AutomationElement el)
            {
                try
                {
                    if (el.Current.IsOffscreen)
                        return false;
                    if (el.Current.ControlType != ControlType.TabItem)
                        return false;
                    string name = (el.Current.Name ?? "").Trim();
                    return GeminiLexicon.ContainsAny(name, hints);
                }
                catch { return false; }
            }, maxNodes);
        }

        private static AutomationElement FindExactInteractive(AutomationElement root, string[] labels, int maxNodes)
        {
            return UiaSupport.FindFirstMatching(root, delegate(AutomationElement el)
            {
                try
                {
                    if (el.Current.IsOffscreen)
                        return false;
                    ControlType ct = el.Current.ControlType;
                    bool interactive =
                        ct == ControlType.Button ||
                        ct == ControlType.MenuItem ||
                        ct == ControlType.TabItem ||
                        ct == ControlType.Hyperlink ||
                        ct == ControlType.ListItem;
                    if (!interactive)
                        return false;
                    string name = (el.Current.Name ?? "").Trim();
                    return GeminiLexicon.EqualsAny(name, labels);
                }
                catch { return false; }
            }, maxNodes);
        }

        private static AutomationElement FindInteractiveByHints(AutomationElement root, string[] hints, int maxNodes)
        {
            return UiaSupport.FindFirstMatching(root, delegate(AutomationElement el)
            {
                try
                {
                    if (el.Current.IsOffscreen)
                        return false;
                    ControlType ct = el.Current.ControlType;
                    bool interactive =
                        ct == ControlType.Button ||
                        ct == ControlType.MenuItem ||
                        ct == ControlType.TabItem ||
                        ct == ControlType.Hyperlink ||
                        ct == ControlType.ListItem;
                    if (!interactive)
                        return false;
                    string name = (el.Current.Name ?? "").Trim();
                    return GeminiLexicon.ContainsAny(name, hints);
                }
                catch { return false; }
            }, maxNodes);
        }

        private static List<AutomationElement> CollectEditableFields(AutomationElement root, int maxNodes)
        {
            var result = new List<AutomationElement>();
            if (root == null)
                return result;
            var queue = new Queue<AutomationElement>();
            queue.Enqueue(root);
            int visited = 0;
            TreeWalker walker = TreeWalker.ControlViewWalker;
            while (queue.Count > 0 && visited < maxNodes)
            {
                AutomationElement cur = queue.Dequeue();
                visited++;
                try
                {
                    ControlType ct = cur.Current.ControlType;
                    if (ct == ControlType.Edit && cur.Current.IsEnabled && !cur.Current.IsOffscreen)
                    {
                        result.Add(cur);
                    }
                    AutomationElement child = walker.GetFirstChild(cur);
                    while (child != null)
                    {
                        queue.Enqueue(child);
                        try { child = walker.GetNextSibling(child); }
                        catch { break; }
                    }
                }
                catch { }
            }
            return result;
        }

        private static bool SetElementText(AutomationElement el, string text)
        {
            if (el == null)
                return false;
            try
            {
                el.SetFocus();
                Thread.Sleep(80);
                object valObj;
                if (el.TryGetCurrentPattern(ValuePattern.Pattern, out valObj))
                {
                    var vp = (ValuePattern)valObj;
                    if (!vp.Current.IsReadOnly)
                    {
                        vp.SetValue(text ?? "");
                        return true;
                    }
                }
            }
            catch { }

            try
            {
                SetClipboardTextSta(text ?? "");
                el.SetFocus();
                Thread.Sleep(80);
                SendKeys.SendWait("^a");
                Thread.Sleep(60);
                SendKeys.SendWait("^v");
                Thread.Sleep(120);
                return true;
            }
            catch
            {
                return false;
            }
        }

        private static void SetClipboardTextSta(string text)
        {
            var done = new ManualResetEvent(false);
            var t = new Thread(delegate()
            {
                try { Clipboard.SetText(text ?? ""); }
                catch { }
                finally { done.Set(); }
            });
            t.SetApartmentState(ApartmentState.STA);
            t.IsBackground = true;
            t.Start();
            done.WaitOne(2000);
        }

        private static void ParseSkillMarkdown(string content, out string name, out string desc, out string body)
        {
            name = "gsb";
            desc = "";
            body = content ?? "";
            if (string.IsNullOrEmpty(content))
                return;
            string norm = content.Replace("\r\n", "\n");
            if (!norm.StartsWith("---\n"))
                return;
            int endIdx = norm.IndexOf("\n---\n", 4, StringComparison.Ordinal);
            if (endIdx < 0)
                return;
            string fm = norm.Substring(4, endIdx - 4);
            body = norm.Substring(endIdx + 5).TrimStart('\n');
            string[] lines = fm.Split('\n');
            for (int i = 0; i < lines.Length; i++)
            {
                string line = lines[i].Trim();
                if (line.StartsWith("name:", StringComparison.OrdinalIgnoreCase))
                    name = line.Substring(5).Trim().Trim('"', '\'');
                else if (line.StartsWith("description:", StringComparison.OrdinalIgnoreCase))
                    desc = line.Substring(12).Trim().Trim('"', '\'');
            }
        }

        private static string ComputeSha256Hex(byte[] data)
        {
            using (var sha = SHA256.Create())
            {
                byte[] hash = sha.ComputeHash(data);
                var sb = new StringBuilder(hash.Length * 2);
                for (int i = 0; i < hash.Length; i++)
                    sb.Append(hash[i].ToString("x2"));
                return sb.ToString();
            }
        }

        private static void SaveSkillLocalState(string dataDir, string name, string sha256, string syncedAt)
        {
            try
            {
                Directory.CreateDirectory(dataDir);
                string path = Path.Combine(dataDir, "gemini-skill-state.json");
                var ser = new JavaScriptSerializer();
                var data = new Dictionary<string, object>
                {
                    { "name", name },
                    { "sha256", sha256 },
                    { "syncedAt", syncedAt }
                };
                File.WriteAllText(path, ser.Serialize(data), Utf8NoBom);
            }
            catch { }
        }

        private static Dictionary<string, object> ErrorResult(string code, string message)
        {
            return new Dictionary<string, object>
            {
                { "ok", false },
                { "code", code },
                { "error", message }
            };
        }
    }
}
