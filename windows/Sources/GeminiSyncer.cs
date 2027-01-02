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
    /// - Automated Skill sync to Gemini Desktop ("更多选项 -> 自定义 -> Skill")
    /// - Automated Remote MCP sync & discovery ("更多选项 -> 自定义 -> 关联应用")
    /// </summary>
    public static class GeminiSyncer
    {
        private static readonly object _syncLock = new object();
        private static volatile bool _busy;
        private static readonly Encoding Utf8NoBom = new UTF8Encoding(false);

        public static bool IsBusy { get { return _busy; } }

        private static readonly string[] SkillsTabHints = new[]
        {
            "Skill", "Skills", "技能"
        };

        private static readonly string[] ConnectedAppsHints = new[]
        {
            "关联应用", "已关联的应用", "Connected apps", "Apps", "Extensions"
        };

        private static readonly string[] CreateSkillHints = new[]
        {
            "创建", "新建", "Create", "New skill", "Add skill"
        };

        private static readonly string[] ManualCreateHints = new[]
        {
            "手动创建", "编写指令", "Create manually", "Manual", "Write instructions"
        };

        private static readonly string[] SaveButtonHints = new[]
        {
            "保存", "Save", "更新", "Update"
        };

        private static readonly string[] SavedButtonHints = new[]
        {
            "已保存", "Saved"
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

        private static readonly string[] ContinueButtonHints = new[]
        {
            "下一个", "继续", "下一步", "Next", "Continue"
        };

        private static readonly string[] ConnectButtonHints = new[]
        {
            "关联", "连接", "允许", "保存", "确认", "Connect", "Link", "Allow", "Save", "Confirm"
        };

        private static readonly string[] CancelButtonHints = new[]
        {
            "取消", "Cancel", "关闭", "Close"
        };

        private static readonly string[] NewChatHints = new[]
        {
            "发起新对话", "新建对话", "New chat"
        };

        private static readonly string[] CustomAppsHeaderHints = new[]
        {
            "自定义应用", "Custom apps", "Custom"
        };

        private static readonly string[] SkillErrorHints = new[]
        {
            "安全审查", "未通过", "无法保存", "无法创建", "保存失败", "违反", "不符合", "上传失败",
            "safety review", "safety check", "failed to save", "could not save",
            "couldn't save", "unable to save", "cannot save", "violates", "not allowed"
        };

        private static readonly string[] NameConflictHints = new[]
        {
            "已关联使用此名称的应用", "已存在", "already connected", "already exists", "name is already"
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
                string rawText = File.ReadAllText(skillPath, Encoding.UTF8);
                string name, desc, body;
                ParseSkillMarkdown(rawText, out name, out desc, out body);
                if (!string.IsNullOrEmpty(name))
                    result["name"] = name;

                string canonical = name + "\n" + desc + "\n" + body;
                string sha = ComputeSha256Hex(Encoding.UTF8.GetBytes(canonical));
                result["sha256"] = sha;

                string statePath = Path.Combine(dataDir, "gemini-skill-state.json");
                if (File.Exists(statePath))
                {
                    var ser = new JavaScriptSerializer();
                    var st = ser.Deserialize<Dictionary<string, object>>(File.ReadAllText(statePath, Encoding.UTF8));
                    if (st != null)
                    {
                        string savedSha = "";
                        if (st.ContainsKey("content_sha")) savedSha = Convert.ToString(st["content_sha"]);
                        else if (st.ContainsKey("sha256")) savedSha = Convert.ToString(st["sha256"]);

                        string savedAt = "";
                        if (st.ContainsKey("synced_at")) savedAt = Convert.ToString(st["synced_at"]);
                        else if (st.ContainsKey("syncedAt")) savedAt = Convert.ToString(st["syncedAt"]);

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

            AutomationElement win = null;
            try
            {
                string rawText = File.ReadAllText(skillPath, Encoding.UTF8);
                string name, desc, body;
                ParseSkillMarkdown(rawText, out name, out desc, out body);
                if (string.IsNullOrEmpty(name))
                    name = "gsb";
                string canonical = name + "\n" + desc + "\n" + body;
                string sha = ComputeSha256Hex(Encoding.UTF8.GetBytes(canonical));

                var wins = UiaSupport.FindGeminiWindows();
                if (wins.Count == 0)
                    return ErrorResult("ax.block.not_running", "Gemini 桌面端未运行");

                win = wins[0];
                UiaSupport.FocusWindow(win);
                Thread.Sleep(250);

                // Step 1: Open Customize -> Skill
                if (!EnsureCustomizeOpen(win))
                    return ErrorResult("skill.err.open_skills", "无法打开 Gemini 的「自定义」页面");

                AutomationElement doc = UiaSupport.FindGeminiDocument(win);
                AutomationElement skillsBtn = FindTabByHints(doc, SkillsTabHints, 1200) ?? FindInteractiveByHints(doc, SkillsTabHints, 1200);
                if (skillsBtn == null)
                    return ErrorResult("skill.err.open_skills", "无法打开 Gemini 的「自定义 → Skill」页面");

                UiaSupport.TryInvoke(skillsBtn);

                // Wait for Skills page to finish loading ("创建" button visible)
                AutomationElement createBtn = WaitFor(4500, 150, delegate
                {
                    return FindExactInteractive(UiaSupport.FindGeminiDocument(win), CreateSkillHints, 1200);
                });
                if (createBtn == null)
                    return ErrorResult("skill.err.no_create_btn", "未找到 Skill 页面的「创建」按钮");

                // Allow installed skill cards to materialize before deciding update vs create
                Thread.Sleep(350);

                // Step 2: Open existing gsb skill card, or click 创建 -> 手动创建
                doc = UiaSupport.FindGeminiDocument(win);
                AutomationElement existingSkill = FindExistingSkillCard(doc, name, 1400);
                bool isUpdatingExisting = existingSkill != null;

                if (isUpdatingExisting)
                {
                    UiaSupport.TryInvoke(existingSkill);
                }
                else
                {
                    UiaSupport.TryInvoke(createBtn);
                    AutomationElement manualBtn = WaitFor(3500, 120, delegate
                    {
                        return FindInteractiveByHints(UiaSupport.FindGeminiDocument(win), ManualCreateHints, 1000);
                    });
                    if (manualBtn != null)
                        UiaSupport.TryInvoke(manualBtn);
                }

                // Step 3: Wait for Skill Editor (Group name='Skill editor' + 3 Edit fields)
                AutomationElement editorRoot = null;
                List<AutomationElement> edits = null;
                WaitFor(6500, 200, delegate
                {
                    AutomationElement d = UiaSupport.FindGeminiDocument(win);
                    AutomationElement er = FindSkillEditorRoot(d, 1000) ?? d;
                    var list = CollectEditableFields(er, 1200, true);
                    if (list.Count >= 3)
                    {
                        editorRoot = er;
                        edits = list;
                        return er;
                    }
                    return null;
                });

                if (edits == null || edits.Count < 3)
                    return ErrorResult("skill.err.editor_not_ready", "Skill 编辑器未按时加载完成");

                AutomationElement nameEdit = FindEditByNameHint(edits, new[] { "名称", "Name" }) ?? edits[0];
                AutomationElement descEdit = FindEditByNameHint(edits, new[] { "说明", "描述", "Description" }) ?? edits[1];
                AutomationElement instrEdit = FindEditByNameHint(edits, new[] { "指令", "Instructions" }) ?? edits[2];

                string curName = NormalizeText(GetElementText(nameEdit));
                string curDesc = NormalizeText(GetElementText(descEdit));
                string curInstr = NormalizeText(GetElementText(instrEdit));
                string wantName = NormalizeText(name);
                string wantDesc = NormalizeText(desc);
                string wantInstr = NormalizeText(body);

                if (isUpdatingExisting && !string.IsNullOrEmpty(curName) &&
                    !string.Equals(curName, wantName, StringComparison.OrdinalIgnoreCase))
                {
                    return ErrorResult("skill.err.editor_not_ready", "打开的 Skill 名称不匹配：" + curName);
                }

                AutomationElement saveBtn = FindSkillSaveButton(editorRoot, 600);
                if (isUpdatingExisting &&
                    curName == wantName &&
                    curDesc == wantDesc &&
                    curInstr == wantInstr &&
                    saveBtn != null &&
                    IsSavedButton(saveBtn))
                {
                    string syncedAtNow = DateTime.UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ");
                    SaveSkillLocalState(dataDir, name, sha, syncedAtNow);
                    ExitSkillEditorAndRestoreChat(win);
                    return new Dictionary<string, object>
                    {
                        { "ok", true },
                        { "status", "up_to_date" },
                        { "name", name },
                        { "sha256", sha },
                        { "syncedAt", syncedAtNow },
                        { "upToDate", true },
                        { "message", "Skill 已是最新版本" }
                    };
                }

                // Step 4: Fill fields that differ (ValuePattern first, paste fallback if read-back differs)
                if (curName != wantName)
                    SetElementTextVerified(win, nameEdit, name);
                if (curDesc != wantDesc)
                    SetElementTextVerified(win, descEdit, desc);
                if (curInstr != wantInstr)
                    SetElementTextVerified(win, instrEdit, body);

                // Wait for Save button to become enabled and NOT "已保存"
                AutomationElement readySaveBtn = WaitFor(2500, 120, delegate
                {
                    AutomationElement er = FindSkillEditorRoot(UiaSupport.FindGeminiDocument(win), 1000) ?? UiaSupport.FindGeminiDocument(win);
                    AutomationElement b = FindSkillSaveButton(er, 600);
                    if (b != null)
                    {
                        try
                        {
                            if (b.Current.IsEnabled && !IsSavedButton(b))
                                return b;
                        }
                        catch { }
                    }
                    return null;
                });

                // If React/Angular state didn't notice ValuePattern, re-paste instructions once
                if (readySaveBtn == null)
                {
                    PasteIntoElement(win, instrEdit, body);
                    readySaveBtn = WaitFor(2500, 120, delegate
                    {
                        AutomationElement er = FindSkillEditorRoot(UiaSupport.FindGeminiDocument(win), 1000) ?? UiaSupport.FindGeminiDocument(win);
                        AutomationElement b = FindSkillSaveButton(er, 600);
                        if (b != null)
                        {
                            try
                            {
                                if (b.Current.IsEnabled && !IsSavedButton(b))
                                    return b;
                            }
                            catch { }
                        }
                        return null;
                    });
                }

                if (readySaveBtn == null)
                {
                    // Check if already saved after edits
                    AutomationElement erNow = FindSkillEditorRoot(UiaSupport.FindGeminiDocument(win), 1000) ?? UiaSupport.FindGeminiDocument(win);
                    AutomationElement bNow = FindSkillSaveButton(erNow, 600);
                    if (bNow != null && IsSavedButton(bNow))
                    {
                        string syncedAtEq = DateTime.UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ");
                        SaveSkillLocalState(dataDir, name, sha, syncedAtEq);
                        ExitSkillEditorAndRestoreChat(win);
                        return new Dictionary<string, object>
                        {
                            { "ok", true },
                            { "status", "up_to_date" },
                            { "name", name },
                            { "sha256", sha },
                            { "syncedAt", syncedAtEq },
                            { "upToDate", true },
                            { "message", "Skill 已是最新版本" }
                        };
                    }
                    return ErrorResult("skill.err.save_disabled", "填入 Skill 内容后「保存」按钮仍不可用");
                }

                // Step 5: Click Save and wait for "已保存" / "Saved" (or error banner)
                UiaSupport.TryInvoke(readySaveBtn);

                string saveOutcome = null;
                string saveErrorMsg = null;
                DateTime saveDeadline = DateTime.UtcNow.AddSeconds(20);
                while (DateTime.UtcNow < saveDeadline)
                {
                    Thread.Sleep(300);
                    AutomationElement d = UiaSupport.FindGeminiDocument(win);
                    AutomationElement er = FindSkillEditorRoot(d, 1000);
                    if (er == null)
                    {
                        // Editor closed back to Skills list
                        if (FindExactInteractive(d, CreateSkillHints, 800) != null)
                        {
                            saveOutcome = "saved";
                            break;
                        }
                        continue;
                    }

                    string errText = FindTextMatching(er, SkillErrorHints, 500);
                    if (!string.IsNullOrEmpty(errText))
                    {
                        saveOutcome = "error";
                        saveErrorMsg = errText;
                        break;
                    }

                    AutomationElement b = FindSkillSaveButton(er, 500);
                    if (b != null && IsSavedButton(b))
                    {
                        saveOutcome = "saved";
                        break;
                    }
                }

                if (saveOutcome == "error")
                    return ErrorResult("skill.err.rejected", saveErrorMsg);
                if (saveOutcome != "saved")
                    return ErrorResult("skill.err.save_timeout", "等待 Gemini 保存 Skill 超时");

                string syncedAt = DateTime.UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ");
                SaveSkillLocalState(dataDir, name, sha, syncedAt);
                ExitSkillEditorAndRestoreChat(win);

                return new Dictionary<string, object>
                {
                    { "ok", true },
                    { "status", "synced" },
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

                if (!EnsureCustomizeOpen(win))
                    return ErrorResult("sync.err.open_customize", "无法打开 Gemini 的「自定义」页面");

                AutomationElement doc = UiaSupport.FindGeminiDocument(win);
                AutomationElement appsBtn = FindTabByHints(doc, ConnectedAppsHints, 1200) ?? FindInteractiveByHints(doc, ConnectedAppsHints, 1200);
                if (appsBtn != null)
                    UiaSupport.TryInvoke(appsBtn);

                // Wait for "创建自定义应用" button
                AutomationElement addBtn = WaitFor(4500, 150, delegate
                {
                    return FindInteractiveByHints(UiaSupport.FindGeminiDocument(win), AddMcpButtonHints, 1200);
                });
                if (addBtn == null)
                    return ErrorResult("sync.err.no_add_btn", "未找到「创建自定义应用」按钮（请确认 Gemini 已打开「自定义 → 关联应用」）");

                UiaSupport.TryInvoke(addBtn);

                // Step 1: Modal "连接到 MCP 服务器" -> fill URL -> click "下一个"
                AutomationElement modal = WaitFor(5000, 150, delegate
                {
                    return FindModalWindow(UiaSupport.FindGeminiDocument(win), 400);
                });
                if (modal == null)
                    return ErrorResult("sync.err.no_connect_modal", "点击「创建自定义应用」后未弹出连接窗口");

                var edits = CollectEditableFields(modal, 400, true);
                if (edits.Count == 0)
                {
                    DismissModalIfPresent(win);
                    return ErrorResult("sync.err.no_url_input", "弹窗中未出现服务器 URL 输入框");
                }

                AutomationElement urlInput = FindEditByNameHint(edits, new[] { "网址", "URL", "链接", "地址", "http" }) ?? edits[0];
                SetElementTextVerified(win, urlInput, url);

                AutomationElement nextBtn = WaitFor(3000, 120, delegate
                {
                    AutomationElement m = FindModalWindow(UiaSupport.FindGeminiDocument(win), 400);
                    if (m == null) return null;
                    AutomationElement b = FindExactInteractive(m, ContinueButtonHints, 300);
                    try { return (b != null && b.Current.IsEnabled) ? b : null; }
                    catch { return null; }
                });
                if (nextBtn == null)
                {
                    PasteIntoElement(win, urlInput, url);
                    nextBtn = WaitFor(2500, 120, delegate
                    {
                        AutomationElement m = FindModalWindow(UiaSupport.FindGeminiDocument(win), 400);
                        if (m == null) return null;
                        AutomationElement b = FindExactInteractive(m, ContinueButtonHints, 300);
                        try { return (b != null && b.Current.IsEnabled) ? b : null; }
                        catch { return null; }
                    });
                }
                if (nextBtn == null)
                {
                    DismissModalIfPresent(win);
                    return ErrorResult("sync.err.continue_disabled", "填入链接后「下一个」按钮仍不可用，请检查远程链接是否有效");
                }

                UiaSupport.TryInvoke(nextBtn);

                // Step 2: Modal "关联此 MCP 服务器" -> toggle consent CheckBox (even if offscreen!) -> click "关联"
                bool reachedReview = false;
                AutomationElement consentCb = null;
                DateTime step2Deadline = DateTime.UtcNow.AddSeconds(16);
                while (DateTime.UtcNow < step2Deadline)
                {
                    Thread.Sleep(180);
                    AutomationElement m = FindModalWindow(UiaSupport.FindGeminiDocument(win), 400);
                    if (m == null) break;

                    string mName = SafeName(m);
                    if (IsReviewModalName(mName))
                    {
                        reachedReview = true;
                        break;
                    }

                    // IMPORTANT: CheckBox may be offscreen=True below the scrollable consent fold!
                    AutomationElement cb = UiaSupport.FindFirstMatching(m, delegate(AutomationElement el)
                    {
                        try { return el.Current.ControlType == ControlType.CheckBox && el.Current.IsEnabled; }
                        catch { return false; }
                    }, 300);
                    if (cb != null)
                    {
                        consentCb = cb;
                        break;
                    }
                }

                if (!reachedReview)
                {
                    if (consentCb == null)
                    {
                        DismissModalIfPresent(win);
                        return ErrorResult("sync.err.connect_timeout", "等待 MCP 授权确认窗口超时");
                    }

                    UiaSupport.TryInvoke(consentCb);
                    Thread.Sleep(300);

                    AutomationElement allowBtn = WaitFor(3500, 120, delegate
                    {
                        AutomationElement m = FindModalWindow(UiaSupport.FindGeminiDocument(win), 400);
                        if (m == null) return null;
                        AutomationElement b = FindExactInteractive(m, ConnectButtonHints, 300);
                        try { return (b != null && b.Current.IsEnabled) ? b : null; }
                        catch { return null; }
                    });
                    if (allowBtn == null)
                    {
                        DismissModalIfPresent(win);
                        return ErrorResult("sync.err.connect_disabled", "勾选同意后「关联」按钮仍不可用");
                    }

                    UiaSupport.TryInvoke(allowBtn);
                    Thread.Sleep(600);
                    // Fallback to physical click if Chromium InvokePattern didn't trigger submission
                    try
                    {
                        AutomationElement mCheck = FindModalWindow(UiaSupport.FindGeminiDocument(win), 400);
                        if (mCheck != null && !IsReviewModalName(SafeName(mCheck)))
                        {
                            AutomationElement bCheck = FindExactInteractive(mCheck, ConnectButtonHints, 300);
                            if (bCheck != null && bCheck.Current.IsEnabled)
                            {
                                UiaSupport.FocusWindow(win);
                                Thread.Sleep(100);
                                UiaSupport.ClickElement(bCheck);
                            }
                        }
                    }
                    catch { }
                }

                // Step 3: Modal "保存自定义应用" (wait for MCP handshake & tool discovery)
                AutomationElement reviewModal = WaitFor(22000, 250, delegate
                {
                    AutomationElement m = FindModalWindow(UiaSupport.FindGeminiDocument(win), 400);
                    if (m == null) return null;
                    if (IsReviewModalName(SafeName(m)))
                        return m;
                    var reviewEdits = CollectEditableFields(m, 300, true);
                    if (reviewEdits.Count > 0 && FindEditByNameHint(reviewEdits, new[] { "应用名称", "App name", "名称", "Name" }) != null)
                        return m;
                    return null;
                });

                if (reviewModal == null)
                {
                    AutomationElement curModal = FindModalWindow(UiaSupport.FindGeminiDocument(win), 300);
                    if (curModal == null)
                    {
                        RestoreGeminiToNewChat(win);
                        return new Dictionary<string, object>
                        {
                            { "ok", true },
                            { "status", "synced" },
                            { "url", url },
                            { "serverName", string.IsNullOrEmpty(serverName) ? "Gemini Shell Bridge Remote" : serverName },
                            { "message", string.Format("已同步 {0} 到 Gemini 桌面端与网页版", string.IsNullOrEmpty(serverName) ? "Gemini Shell Bridge Remote" : serverName) }
                        };
                    }
                    string curModalName = SafeName(curModal);
                    DismissModalIfPresent(win);
                    return ErrorResult("sync.err.discover_timeout", "等待远端 MCP 握手与工具发现超时（当前弹窗：" + curModalName + "）");
                }

                string effectiveName = (serverName ?? "").Trim();
                var appNameEdits = CollectEditableFields(reviewModal, 300, true);
                AutomationElement appNameEdit = appNameEdits.Count > 0 ? appNameEdits[0] : null;
                if (appNameEdit != null)
                {
                    string autoName = NormalizeText(GetElementText(appNameEdit));
                    if (string.IsNullOrEmpty(effectiveName))
                        effectiveName = string.IsNullOrEmpty(autoName) ? "Gemini Shell Bridge Remote" : autoName;
                    else if (!string.Equals(autoName, effectiveName, StringComparison.Ordinal))
                    {
                        SetElementTextVerified(win, appNameEdit, effectiveName);
                        Thread.Sleep(350);
                    }
                }

                // Check for name conflict ("已关联使用此名称的应用。")
                reviewModal = FindModalWindow(UiaSupport.FindGeminiDocument(win), 400);
                if (reviewModal != null)
                {
                    string conflict = FindTextMatching(reviewModal, NameConflictHints, 300);
                    AutomationElement finalBtn = FindExactInteractive(reviewModal, ConnectButtonHints, 300);
                    bool finalEnabled = false;
                    try { finalEnabled = finalBtn != null && finalBtn.Current.IsEnabled; } catch { }

                    if (!string.IsNullOrEmpty(conflict) && !finalEnabled)
                    {
                        DismissModalIfPresent(win);
                        return ErrorResult(
                            "sync.err.name_conflict",
                            string.Format("已存在名为「{0}」的关联应用（{1}）。请指定不同的应用名称，或先在 Gemini「自定义 → 关联应用」中移除旧条目。", effectiveName, conflict));
                    }

                    if (finalBtn == null || !finalEnabled)
                    {
                        finalBtn = WaitFor(2500, 120, delegate
                        {
                            AutomationElement m = FindModalWindow(UiaSupport.FindGeminiDocument(win), 400);
                            if (m == null) return null;
                            AutomationElement b = FindExactInteractive(m, ConnectButtonHints, 300);
                            try { return (b != null && b.Current.IsEnabled) ? b : null; }
                            catch { return null; }
                        });
                    }

                    if (finalBtn == null)
                    {
                        DismissModalIfPresent(win);
                        return ErrorResult("sync.err.save_disabled", "「保存自定义应用」页面的「关联」按钮不可用");
                    }

                    UiaSupport.TryInvoke(finalBtn);
                    Thread.Sleep(500);
                    try
                    {
                        AutomationElement mCheck2 = FindModalWindow(UiaSupport.FindGeminiDocument(win), 400);
                        if (mCheck2 != null)
                        {
                            AutomationElement bCheck2 = FindExactInteractive(mCheck2, ConnectButtonHints, 300);
                            if (bCheck2 != null && bCheck2.Current.IsEnabled)
                            {
                                UiaSupport.FocusWindow(win);
                                Thread.Sleep(80);
                                UiaSupport.ClickElement(bCheck2);
                            }
                        }
                    }
                    catch { }
                }

                // Wait for modal to close
                bool closed = WaitFor(12000, 200, delegate
                {
                    return FindModalWindow(UiaSupport.FindGeminiDocument(win), 300) == null ? win : null;
                }) != null;

                if (!closed)
                {
                    DismissModalIfPresent(win);
                    return ErrorResult("sync.err.modal_not_closed", "点击「关联」后弹窗未按时关闭");
                }

                RestoreGeminiToNewChat(win);
                return new Dictionary<string, object>
                {
                    { "ok", true },
                    { "status", "synced" },
                    { "url", url },
                    { "serverName", effectiveName },
                    { "message", string.Format("已同步 {0} 到 Gemini 桌面端与网页版", effectiveName) }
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

                if (!EnsureCustomizeOpen(win))
                    return ErrorResult("sync.err.open_customize", "无法打开 Gemini 的「自定义」页面");

                AutomationElement doc = UiaSupport.FindGeminiDocument(win);
                AutomationElement appsBtn = FindTabByHints(doc, ConnectedAppsHints, 1200) ?? FindInteractiveByHints(doc, ConnectedAppsHints, 1200);
                if (appsBtn != null)
                    UiaSupport.TryInvoke(appsBtn);

                WaitFor(4000, 150, delegate
                {
                    return FindInteractiveByHints(UiaSupport.FindGeminiDocument(win), AddMcpButtonHints, 1200);
                });
                Thread.Sleep(250);

                var dumps = UiaSupport.DumpGeminiWindows(1000, 22);
                var discovered = new List<string>();
                var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

                for (int w = 0; w < dumps.Count; w++)
                {
                    var nodes = dumps[w].nodes;
                    bool inCustomSection = false;
                    for (int i = 0; i < nodes.Count; i++)
                    {
                        var n = nodes[i];
                        if (n == null) continue;
                        string name = (n.name ?? "").Trim();
                        string ct = n.controlType ?? "";
                        if (string.IsNullOrEmpty(name)) continue;

                        if (ct == "Text" && GeminiLexicon.EqualsAny(name, CustomAppsHeaderHints))
                        {
                            inCustomSection = true;
                            continue;
                        }
                        if (!inCustomSection)
                            continue;

                        // Custom app cards live directly under "自定义应用" even when offscreen=True
                        if (ct == "Button")
                        {
                            if (name.EndsWith("的更多选项", StringComparison.Ordinal) ||
                                name.EndsWith("More options", StringComparison.OrdinalIgnoreCase) ||
                                name.StartsWith("添加", StringComparison.Ordinal) ||
                                name.StartsWith("Add ", StringComparison.OrdinalIgnoreCase) ||
                                GeminiLexicon.EqualsAny(name, AddMcpButtonHints) ||
                                GeminiLexicon.EqualsAny(name, new[] {
                                    "立即试用", "Try now", "Try it now", "关闭", "Close",
                                    "撤销", "Undo", "了解详情", "Learn more",
                                    "完成", "Done", "取消", "Cancel", "确定", "OK",
                                    "保存", "Save", "删除", "Delete", "移除", "Remove"
                                }))
                            {
                                continue;
                            }
                            if (name.Length >= 2 && name.Length <= 80 && seen.Add(name))
                                discovered.Add(name);
                        }
                    }
                }

                discovered.Sort(StringComparer.OrdinalIgnoreCase);
                RestoreGeminiToNewChat(win);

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

        private static readonly string[] DeleteMenuLabels = new[]
        {
            "删除", "Delete"
        };

        private static readonly string[] DeleteConfirmLabels = new[]
        {
            "删除", "确认删除", "确定", "确认", "Delete", "Confirm"
        };

        public static Dictionary<string, object> DeleteSessions(
            List<string> titles,
            Func<bool> shouldCancel,
            Action<int, int, string, bool> onProgress)
        {
            int total = titles != null ? titles.Count : 0;
            if (total == 0)
            {
                return new Dictionary<string, object>
                {
                    { "ok", true },
                    { "total", 0 },
                    { "deletedTitles", new List<string>() },
                    { "failedTitles", new List<string>() },
                    { "cancelled", false },
                    { "message", "未选择任何会话" }
                };
            }

            if (UiaSupport.CurrentSessionId() <= 0)
                return ErrorResult("sessions.mgr.need_ax", "需要交互式桌面会话（Session 1）才能删除会话");

            lock (_syncLock)
            {
                if (_busy)
                    return ErrorResult("sessions.mgr.busy", "另一项 UI 自动化任务正在运行，请稍后重试");
                _busy = true;
            }

            var deleted = new List<string>();
            var failed = new List<string>();
            bool cancelled = false;
            try
            {
                var wins = UiaSupport.FindGeminiWindows();
                if (wins.Count == 0)
                    return ErrorResult("sessions.mgr.no_window", "未找到运行中的 Gemini 窗口");

                AutomationElement win = wins[0];
                UiaSupport.FocusWindow(win);
                Thread.Sleep(220);

                DismissModalIfPresent(win);

                // Ensure sidebar is expanded
                AutomationElement doc = UiaSupport.FindGeminiDocument(win);
                AutomationElement openSidebar = FindInteractiveByHints(doc, OpenSidebarHints, 800);
                if (openSidebar != null)
                {
                    UiaSupport.TryInvoke(openSidebar);
                    Thread.Sleep(400);
                }

                for (int i = 0; i < total; i++)
                {
                    if (shouldCancel != null && shouldCancel())
                    {
                        cancelled = true;
                        break;
                    }

                    string title = (titles[i] ?? "").Trim();
                    if (string.IsNullOrEmpty(title))
                        continue;

                    if (onProgress != null)
                        onProgress(i, total, title, false);

                    bool ok = DeleteSingleSessionCore(win, title);
                    if (ok)
                        deleted.Add(title);
                    else
                        failed.Add(title);

                    if (onProgress != null)
                        onProgress(i + 1, total, title, ok);

                    if (i + 1 < total)
                        Thread.Sleep(180);
                }

                string summary;
                if (cancelled)
                    summary = string.Format("已停止，共删除 {0} 个会话", deleted.Count);
                else if (failed.Count == 0)
                    summary = string.Format("已删除 {0} 个会话", deleted.Count);
                else
                    summary = string.Format("已删除 {0} 个会话，{1} 个失败", deleted.Count, failed.Count);

                return new Dictionary<string, object>
                {
                    { "ok", failed.Count == 0 },
                    { "total", total },
                    { "deletedTitles", deleted },
                    { "failedTitles", failed },
                    { "cancelled", cancelled },
                    { "message", summary }
                };
            }
            catch (Exception ex)
            {
                return ErrorResult("sessions.delete.err", ex.Message);
            }
            finally
            {
                _busy = false;
            }
        }

        private static bool DeleteSingleSessionCore(AutomationElement win, string title)
        {
            try
            {
                AutomationElement doc = UiaSupport.FindGeminiDocument(win);
                if (doc == null) return false;

                AutomationElement moreBtn = FindSessionMoreOptionsButton(doc, title);
                if (moreBtn == null)
                    return false;

                UiaSupport.TryInvoke(moreBtn);
                AutomationElement deleteItem = WaitFor(2200, 100, delegate
                {
                    return FindDeleteMenuItem(UiaSupport.FindGeminiDocument(win), 1000);
                });
                if (deleteItem == null)
                {
                    UiaSupport.FocusWindow(win);
                    Thread.Sleep(80);
                    UiaSupport.ClickElement(moreBtn);
                    deleteItem = WaitFor(2200, 100, delegate
                    {
                        return FindDeleteMenuItem(UiaSupport.FindGeminiDocument(win), 1000);
                    });
                }
                if (deleteItem == null)
                    return false;

                UiaSupport.TryInvoke(deleteItem);
                Thread.Sleep(150);

                AutomationElement confirmBtn = WaitFor(3200, 120, delegate
                {
                    AutomationElement d = UiaSupport.FindGeminiDocument(win);
                    AutomationElement m = FindModalWindow(d, 500);
                    if (m != null)
                    {
                        AutomationElement b = FindExactInteractive(m, DeleteConfirmLabels, 300);
                        try { return (b != null && b.Current.IsEnabled) ? b : null; }
                        catch { return null; }
                    }
                    return null;
                });

                if (confirmBtn != null)
                {
                    UiaSupport.TryInvoke(confirmBtn);
                    Thread.Sleep(250);
                    AutomationElement stillModal = FindModalWindow(UiaSupport.FindGeminiDocument(win), 400);
                    if (stillModal != null)
                    {
                        AutomationElement b2 = FindExactInteractive(stillModal, DeleteConfirmLabels, 300);
                        if (b2 != null)
                        {
                            UiaSupport.FocusWindow(win);
                            Thread.Sleep(80);
                            UiaSupport.ClickElement(b2);
                        }
                    }
                    WaitFor(4000, 150, delegate
                    {
                        return FindModalWindow(UiaSupport.FindGeminiDocument(win), 300) == null ? win : null;
                    });
                }

                Thread.Sleep(200);
                return true;
            }
            catch
            {
                DismissModalIfPresent(win);
                return false;
            }
        }

        private static AutomationElement FindSessionMoreOptionsButton(AutomationElement doc, string title)
        {
            string zhExact = "“" + title + "”的更多选项";
            string zhPlain = title + "的更多选项";
            string enExact1 = "More options for " + title;
            string enExact2 = title + " more options";

            AutomationElement direct = UiaSupport.FindFirstMatching(doc, delegate(AutomationElement el)
            {
                try
                {
                    if (el.Current.ControlType != ControlType.Button)
                        return false;
                    string n = (el.Current.Name ?? "").Trim();
                    return string.Equals(n, zhExact, StringComparison.OrdinalIgnoreCase) ||
                           string.Equals(n, zhPlain, StringComparison.OrdinalIgnoreCase) ||
                           string.Equals(n, enExact1, StringComparison.OrdinalIgnoreCase) ||
                           string.Equals(n, enExact2, StringComparison.OrdinalIgnoreCase) ||
                           (n.IndexOf(title, StringComparison.OrdinalIgnoreCase) >= 0 &&
                            (n.IndexOf("更多选项", StringComparison.Ordinal) >= 0 || n.IndexOf("More options", StringComparison.OrdinalIgnoreCase) >= 0));
                }
                catch { return false; }
            }, 1400);
            if (direct != null)
                return direct;

            AutomationElement link = UiaSupport.FindFirstMatching(doc, delegate(AutomationElement el)
            {
                try
                {
                    ControlType ct = el.Current.ControlType;
                    if (ct != ControlType.Hyperlink && ct != ControlType.ListItem && ct != ControlType.Button)
                        return false;
                    return string.Equals((el.Current.Name ?? "").Trim(), title, StringComparison.OrdinalIgnoreCase);
                }
                catch { return false; }
            }, 1400);
            if (link == null)
                return null;

            System.Windows.Rect lr;
            try { lr = link.Current.BoundingRectangle; }
            catch { return null; }
            if (lr.IsEmpty) return null;
            double cy = lr.Y + lr.Height / 2.0;

            return UiaSupport.FindFirstMatching(doc, delegate(AutomationElement el)
            {
                try
                {
                    if (el.Current.ControlType != ControlType.Button)
                        return false;
                    string n = (el.Current.Name ?? "").Trim();
                    if (n.IndexOf("更多选项", StringComparison.Ordinal) < 0 && n.IndexOf("More options", StringComparison.OrdinalIgnoreCase) < 0)
                        return false;
                    System.Windows.Rect r = el.Current.BoundingRectangle;
                    if (r.IsEmpty) return false;
                    double ey = r.Y + r.Height / 2.0;
                    return Math.Abs(ey - cy) <= 24.0 && r.X < 900;
                }
                catch { return false; }
            }, 1400);
        }

        private static AutomationElement FindDeleteMenuItem(AutomationElement doc, int maxNodes)
        {
            return UiaSupport.FindFirstMatching(doc, delegate(AutomationElement el)
            {
                try
                {
                    if (el.Current.IsOffscreen)
                        return false;
                    ControlType ct = el.Current.ControlType;
                    if (ct != ControlType.MenuItem && ct != ControlType.Button && ct != ControlType.ListItem)
                        return false;
                    string n = (el.Current.Name ?? "").Trim();
                    return GeminiLexicon.EqualsAny(n, DeleteMenuLabels);
                }
                catch { return false; }
            }, maxNodes);
        }

        private static bool EnsureCustomizeOpen(AutomationElement win)
        {
            AutomationElement doc = UiaSupport.FindGeminiDocument(win);
            if (doc == null)
                return false;

            // Dismiss any leftover modal dialog first
            DismissModalIfPresent(win);

            // If currently inside Skill editor, click its back button ("Skill")
            doc = UiaSupport.FindGeminiDocument(win);
            AutomationElement editorRoot = FindSkillEditorRoot(doc, 800);
            if (editorRoot != null)
            {
                AutomationElement backBtn = FindExactInteractive(editorRoot, SkillsTabHints, 200);
                if (backBtn != null)
                {
                    UiaSupport.TryInvoke(backBtn);
                    Thread.Sleep(450);
                }
            }

            doc = UiaSupport.FindGeminiDocument(win);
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
                    custBtn = WaitFor(2200, 120, delegate
                    {
                        return FindExactInteractive(UiaSupport.FindGeminiDocument(win), new[] { "自定义", "Customize" }, 1200);
                    });
                }
            }

            if (custBtn == null)
                return false;

            UiaSupport.TryInvoke(custBtn);
            return WaitFor(4000, 150, delegate
            {
                AutomationElement d = UiaSupport.FindGeminiDocument(win);
                return FindTabByHints(d, SkillsTabHints, 800) ?? FindTabByHints(d, ConnectedAppsHints, 800);
            }) != null;
        }

        private static void ExitSkillEditorAndRestoreChat(AutomationElement win)
        {
            try
            {
                AutomationElement d = UiaSupport.FindGeminiDocument(win);
                AutomationElement er = FindSkillEditorRoot(d, 800);
                if (er != null)
                {
                    AutomationElement backBtn = FindExactInteractive(er, SkillsTabHints, 200);
                    if (backBtn != null)
                    {
                        UiaSupport.TryInvoke(backBtn);
                        Thread.Sleep(350);
                    }
                }
            }
            catch { }
            RestoreGeminiToNewChat(win);
        }

        private static void RestoreGeminiToNewChat(AutomationElement win)
        {
            try
            {
                AutomationElement d = UiaSupport.FindGeminiDocument(win);
                AutomationElement newChat = FindExactInteractive(d, NewChatHints, 800);
                if (newChat != null)
                {
                    UiaSupport.TryInvoke(newChat);
                    Thread.Sleep(250);
                }
            }
            catch { }
        }

        private static void DismissModalIfPresent(AutomationElement win)
        {
            try
            {
                AutomationElement m = FindModalWindow(UiaSupport.FindGeminiDocument(win), 400);
                if (m != null)
                {
                    AutomationElement cancelBtn = FindExactInteractive(m, CancelButtonHints, 200);
                    if (cancelBtn != null)
                    {
                        UiaSupport.TryInvoke(cancelBtn);
                        Thread.Sleep(350);
                    }
                }
            }
            catch { }
        }

        private static AutomationElement FindModalWindow(AutomationElement root, int maxNodes)
        {
            return UiaSupport.FindFirstMatching(root, delegate(AutomationElement el)
            {
                try
                {
                    if (el.Current.ControlType != ControlType.Window)
                        return false;
                    string n = (el.Current.Name ?? "").Trim();
                    return !string.IsNullOrEmpty(n);
                }
                catch { return false; }
            }, maxNodes);
        }

        private static bool IsReviewModalName(string name)
        {
            if (string.IsNullOrEmpty(name)) return false;
            return name.IndexOf("保存自定义应用", StringComparison.Ordinal) >= 0 ||
                   name.IndexOf("Save custom app", StringComparison.OrdinalIgnoreCase) >= 0 ||
                   name.IndexOf("Review", StringComparison.OrdinalIgnoreCase) >= 0;
        }

        private static AutomationElement FindSkillEditorRoot(AutomationElement root, int maxNodes)
        {
            return UiaSupport.FindFirstMatching(root, delegate(AutomationElement el)
            {
                try
                {
                    if (el.Current.ControlType != ControlType.Group)
                        return false;
                    string n = (el.Current.Name ?? "").Trim();
                    return string.Equals(n, "Skill editor", StringComparison.OrdinalIgnoreCase) ||
                           n.IndexOf("Skill 编辑器", StringComparison.OrdinalIgnoreCase) >= 0;
                }
                catch { return false; }
            }, maxNodes);
        }

        private static AutomationElement FindExistingSkillCard(AutomationElement root, string name, int maxNodes)
        {
            return UiaSupport.FindFirstMatching(root, delegate(AutomationElement el)
            {
                try
                {
                    ControlType ct = el.Current.ControlType;
                    if (ct != ControlType.Button && ct != ControlType.ListItem && ct != ControlType.Hyperlink)
                        return false;
                    string n = (el.Current.Name ?? "").Trim();
                    if (n.EndsWith("的更多选项", StringComparison.Ordinal) || n.EndsWith("More options", StringComparison.OrdinalIgnoreCase))
                        return false;
                    return string.Equals(n, name, StringComparison.OrdinalIgnoreCase) ||
                           n.StartsWith(name + ",", StringComparison.OrdinalIgnoreCase) ||
                           n.StartsWith(name + "、", StringComparison.OrdinalIgnoreCase) ||
                           n.StartsWith(name + " ", StringComparison.OrdinalIgnoreCase);
                }
                catch { return false; }
            }, maxNodes);
        }

        private static AutomationElement FindSkillSaveButton(AutomationElement root, int maxNodes)
        {
            return UiaSupport.FindFirstMatching(root, delegate(AutomationElement el)
            {
                try
                {
                    if (el.Current.ControlType != ControlType.Button)
                        return false;
                    string n = (el.Current.Name ?? "").Trim();
                    return GeminiLexicon.EqualsAny(n, SaveButtonHints) || GeminiLexicon.EqualsAny(n, SavedButtonHints);
                }
                catch { return false; }
            }, maxNodes);
        }

        private static bool IsSavedButton(AutomationElement btn)
        {
            try
            {
                string n = (btn.Current.Name ?? "").Trim();
                return GeminiLexicon.EqualsAny(n, SavedButtonHints);
            }
            catch { return false; }
        }

        private static AutomationElement FindEditByNameHint(List<AutomationElement> edits, string[] hints)
        {
            for (int i = 0; i < edits.Count; i++)
            {
                string n = SafeName(edits[i]);
                if (GeminiLexicon.ContainsAny(n, hints))
                    return edits[i];
            }
            return null;
        }

        private static string FindTextMatching(AutomationElement root, string[] hints, int maxNodes)
        {
            string found = null;
            UiaSupport.FindFirstMatching(root, delegate(AutomationElement el)
            {
                try
                {
                    if (el.Current.ControlType != ControlType.Text)
                        return false;
                    string n = (el.Current.Name ?? "").Trim();
                    if (n.Length > 0 && n.Length <= 240 && GeminiLexicon.ContainsAny(n, hints))
                    {
                        found = n;
                        return true;
                    }
                }
                catch { }
                return false;
            }, maxNodes);
            return found;
        }

        private static AutomationElement WaitFor(int timeoutMs, int pollMs, Func<AutomationElement> probe)
        {
            DateTime deadline = DateTime.UtcNow.AddMilliseconds(timeoutMs);
            while (DateTime.UtcNow < deadline)
            {
                try
                {
                    AutomationElement hit = probe();
                    if (hit != null)
                        return hit;
                }
                catch { }
                Thread.Sleep(pollMs);
            }
            return null;
        }

        private static string SafeName(AutomationElement el)
        {
            if (el == null) return "";
            try { return (el.Current.Name ?? "").Trim(); }
            catch { return ""; }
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

        private static List<AutomationElement> CollectEditableFields(AutomationElement root, int maxNodes, bool includeOffscreen)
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
                    if (ct == ControlType.Edit && cur.Current.IsEnabled && (includeOffscreen || !cur.Current.IsOffscreen))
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

        private static string GetElementText(AutomationElement el)
        {
            if (el == null) return "";
            try
            {
                object valObj;
                if (el.TryGetCurrentPattern(ValuePattern.Pattern, out valObj))
                    return ((ValuePattern)valObj).Current.Value ?? "";
            }
            catch { }
            try
            {
                object tpObj;
                if (el.TryGetCurrentPattern(TextPattern.Pattern, out tpObj))
                    return ((TextPattern)tpObj).DocumentRange.GetText(-1) ?? "";
            }
            catch { }
            return "";
        }

        private static string NormalizeText(string s)
        {
            if (string.IsNullOrEmpty(s)) return "";
            return s.Replace("\r\n", "\n").Replace("\r", "\n").Trim();
        }

        private static bool SetElementTextVerified(AutomationElement win, AutomationElement el, string text)
        {
            if (el == null)
                return false;
            string want = NormalizeText(text);
            try
            {
                el.SetFocus();
                Thread.Sleep(60);
                object valObj;
                if (el.TryGetCurrentPattern(ValuePattern.Pattern, out valObj))
                {
                    var vp = (ValuePattern)valObj;
                    if (!vp.Current.IsReadOnly)
                    {
                        vp.SetValue(text ?? "");
                        Thread.Sleep(100);
                        if (NormalizeText(GetElementText(el)) == want)
                            return true;
                    }
                }
            }
            catch { }

            return PasteIntoElement(win, el, text);
        }

        private static bool PasteIntoElement(AutomationElement win, AutomationElement el, string text)
        {
            if (el == null) return false;
            string prevClip = GetClipboardTextSta();
            try
            {
                UiaSupport.FocusWindow(win);
                try { el.SetFocus(); } catch { }
                UiaSupport.ClickElement(el);
                Thread.Sleep(80);

                SetClipboardTextSta(text ?? "");
                Thread.Sleep(40);
                SendKeys.SendWait("^a");
                Thread.Sleep(50);
                SendKeys.SendWait("{BACKSPACE}");
                Thread.Sleep(50);
                SendKeys.SendWait("^v");
                Thread.Sleep(160);
                return true;
            }
            catch
            {
                return false;
            }
            finally
            {
                if (prevClip != null)
                    SetClipboardTextSta(prevClip);
            }
        }

        private static string GetClipboardTextSta()
        {
            string res = null;
            var done = new ManualResetEvent(false);
            var t = new Thread(delegate()
            {
                try
                {
                    if (Clipboard.ContainsText())
                        res = Clipboard.GetText();
                }
                catch { }
                finally { done.Set(); }
            });
            t.SetApartmentState(ApartmentState.STA);
            t.IsBackground = true;
            t.Start();
            done.WaitOne(1500);
            return res;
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
            body = (content ?? "").Replace("\r\n", "\n").Trim();
            if (string.IsNullOrEmpty(content))
                return;
            string norm = content.Replace("\r\n", "\n");
            if (!norm.StartsWith("---\n"))
                return;
            int endIdx = norm.IndexOf("\n---\n", 4, StringComparison.Ordinal);
            if (endIdx < 0)
                return;
            string fm = norm.Substring(4, endIdx - 4);
            body = norm.Substring(endIdx + 5).Trim();
            string[] lines = fm.Split('\n');
            for (int i = 0; i < lines.Length; i++)
            {
                string line = lines[i].Trim();
                if (line.StartsWith("name:", StringComparison.OrdinalIgnoreCase))
                    name = StripYamlQuotes(line.Substring(5));
                else if (line.StartsWith("description:", StringComparison.OrdinalIgnoreCase))
                    desc = StripYamlQuotes(line.Substring(12));
            }
        }

        private static string StripYamlQuotes(string raw)
        {
            string s = (raw ?? "").Trim();
            if (s.Length >= 2 && ((s[0] == '"' && s[s.Length - 1] == '"') || (s[0] == '\'' && s[s.Length - 1] == '\'')))
                s = s.Substring(1, s.Length - 2).Trim();
            return s;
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
                    { "installed", true },
                    { "sha256", sha256 },
                    { "content_sha", sha256 },
                    { "syncedAt", syncedAt },
                    { "synced_at", syncedAt }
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
