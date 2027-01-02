using System;
using System.Collections;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Web.Script.Serialization;
using System.Windows.Forms;
using System.Windows.Automation;

namespace GeminiShellBridge
{
    /// <summary>
    /// Native Windows system tray controller + loopback control-panel HTTP bridge.
    /// Full macOS PreferencesPanel parity on Windows 10/11 with zero NuGet deps.
    /// </summary>
    public class TrayController : IDisposable
    {
        private const uint ES_CONTINUOUS = 0x80000000;
        private const uint ES_SYSTEM_REQUIRED = 0x00000001;

        [DllImport("kernel32.dll", CharSet = CharSet.Auto, SetLastError = true)]
        private static extern uint SetThreadExecutionState(uint esFlags);

        private readonly string _dataDir;
        private readonly string _mediaRoot;
        private readonly string _uiHtmlPath;
        private readonly string _repoRoot;
        private readonly string _token;
        private readonly object _stateLock = new object();

        private HttpListener _listener;
        private Thread _httpThread;
        private NotifyIcon _trayIcon;
        private int _port;
        private volatile bool _stopped;

        private ApproverEngine _approver;
        private Thread _approverThread;
        private volatile bool _installingCloudflared;
        private string _cloudflaredInstallError = "";
        private string _cloudflaredInstallStatus = "";

        private readonly object _deleteLock = new object();
        private volatile bool _deletingSessions;
        private volatile bool _cancelDeleteSessions;
        private int _deleteTotal;
        private int _deleteCompleted;
        private string _deleteCurrentTitle = "";
        private Dictionary<string, object> _deleteLastResult;

        public TrayController(string dataDir, string mediaRoot, string uiHtmlPath)
        {
            _dataDir = dataDir;
            _mediaRoot = mediaRoot;
            _uiHtmlPath = uiHtmlPath;
            _repoRoot = ResolveRepoRoot(uiHtmlPath);
            _token = Guid.NewGuid().ToString("N");
        }

        private static string ResolveRepoRoot(string uiHtmlPath)
        {
            try
            {
                string dir = Path.GetDirectoryName(Path.GetFullPath(uiHtmlPath));
                for (int i = 0; i < 6 && !string.IsNullOrEmpty(dir); i++)
                {
                    if (File.Exists(Path.Combine(dir, "src", "bridge_helper.py")))
                        return dir;
                    dir = Path.GetDirectoryName(dir);
                }
            }
            catch { }

            try
            {
                string dir = AppDomain.CurrentDomain.BaseDirectory;
                for (int i = 0; i < 6 && !string.IsNullOrEmpty(dir); i++)
                {
                    if (File.Exists(Path.Combine(dir, "src", "bridge_helper.py")))
                        return dir;
                    dir = Path.GetDirectoryName(dir);
                }
            }
            catch { }

            return AppDomain.CurrentDomain.BaseDirectory;
        }

        public void Run()
        {
            try { Directory.CreateDirectory(_dataDir); } catch { }
            try { Directory.CreateDirectory(GetLogDir()); } catch { }

            ApplyPrefsSideEffects(LoadPrefs());
            StartLocalServer();

            // Auto-start local ConPTY helper in background just like macOS HelperSupervisor
            ThreadPool.QueueUserWorkItem(delegate
            {
                try { StartOrRepairHelper(); } catch { }
            });

            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);

            var menu = new ContextMenuStrip();
            menu.Items.Add("打开控制面板...", null, delegate { OpenPanelWindow(); });
            menu.Items.Add(new ToolStripSeparator());
            menu.Items.Add("打开日志文件夹", null, delegate { OpenLogTarget("folder"); });
            menu.Items.Add(new ToolStripSeparator());
            menu.Items.Add("退出 Gemini Shell Bridge", null, delegate { Application.Exit(); });

            _trayIcon = new NotifyIcon();
            _trayIcon.Icon = SystemIcons.Application;
            _trayIcon.Text = "Gemini Shell Bridge (Windows)";
            _trayIcon.ContextMenuStrip = menu;
            _trayIcon.Visible = true;
            _trayIcon.DoubleClick += delegate { OpenPanelWindow(); };

            OpenPanelWindow();
            Application.Run();
        }

        private string GetLogDir()
        {
            string envLog = Environment.GetEnvironmentVariable("GSB_LOG_DIR");
            if (!string.IsNullOrEmpty(envLog))
                return envLog;
            return Path.Combine(_dataDir, "logs");
        }

        private string GetPrefsPath() { return Path.Combine(_dataDir, "win-prefs.json"); }
        private string GetRemoteConfigPath() { return Path.Combine(_dataDir, "remote-config.json"); }
        private string GetRemoteStatePath() { return Path.Combine(_dataDir, "remote-state.json"); }
        private string GetPreregisterPath() { return Path.Combine(_dataDir, "mcp-preregister.json"); }
        private string GetHooksConfigPath() { return Path.Combine(_dataDir, "hooks-config.json"); }
        private string GetAgentConfigPath() { return Path.Combine(_dataDir, "agent-config.json"); }

        private string ResolveSkillPath(string kind)
        {
            string sub = (kind == "gsb-agent") ? "gsb-agent" : "gsb";
            string p1 = Path.Combine(_repoRoot, "skills", sub, "SKILL.md");
            if (File.Exists(p1))
                return p1;
            string home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            string p2 = Path.Combine(home, ".agents", "skills", sub, "SKILL.md");
            if (File.Exists(p2))
                return p2;
            return p1;
        }

        private void StartLocalServer()
        {
            var rng = new Random();
            for (int attempt = 0; attempt < 25; attempt++)
            {
                int candidate = 19100 + rng.Next(0, 800);
                var listener = new HttpListener();
                listener.Prefixes.Add(string.Format("http://127.0.0.1:{0}/", candidate));
                try
                {
                    listener.Start();
                    _listener = listener;
                    _port = candidate;
                    break;
                }
                catch
                {
                    try { listener.Close(); } catch { }
                }
            }
            if (_listener == null)
                throw new InvalidOperationException("Failed to bind local control panel HTTP port");

            _httpThread = new Thread(new ThreadStart(HttpLoop));
            _httpThread.IsBackground = true;
            _httpThread.Start();
        }

        private void OpenPanelWindow()
        {
            string url = string.Format("http://127.0.0.1:{0}/?token={1}", _port, _token);
            string[] edgeCandidates = new[]
            {
                Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFilesX86), "Microsoft", "Edge", "Application", "msedge.exe"),
                Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "Microsoft", "Edge", "Application", "msedge.exe")
            };
            string userDataDir = Path.Combine(_dataDir, "panel-profile");
            for (int i = 0; i < edgeCandidates.Length; i++)
            {
                if (File.Exists(edgeCandidates[i]))
                {
                    try
                    {
                        string args = string.Format(
                            "--app=\"{0}\" --window-size=560,730 --user-data-dir=\"{1}\" --no-first-run --disable-extensions",
                            url,
                            userDataDir);
                        var psi = new ProcessStartInfo(edgeCandidates[i], args);
                        psi.UseShellExecute = false;
                        Process.Start(psi);
                        return;
                    }
                    catch { }
                }
            }
            try
            {
                Process.Start(new ProcessStartInfo(url) { UseShellExecute = true });
            }
            catch { }
        }

        private void HttpLoop()
        {
            while (!_stopped && _listener != null && _listener.IsListening)
            {
                HttpListenerContext ctx = null;
                try
                {
                    ctx = _listener.GetContext();
                }
                catch
                {
                    break;
                }

                HttpListenerContext captured = ctx;
                ThreadPool.QueueUserWorkItem(delegate
                {
                    var reqSerializer = new JavaScriptSerializer();
                    reqSerializer.MaxJsonLength = 16 * 1024 * 1024;
                    try
                    {
                        HandleRequest(captured, reqSerializer);
                    }
                    catch (Exception ex)
                    {
                        try
                        {
                            WriteJson(captured.Response, 500, reqSerializer.Serialize(new Dictionary<string, object>
                            {
                                { "ok", false },
                                { "error", ex.Message }
                            }));
                        }
                        catch { }
                    }
                });
            }
        }

        private void HandleRequest(HttpListenerContext ctx, JavaScriptSerializer serializer)
        {
            string path = ctx.Request.Url.AbsolutePath ?? "/";
            string method = ctx.Request.HttpMethod ?? "GET";
            string reqToken = ctx.Request.QueryString["token"] ?? ctx.Request.Headers["X-GSB-Token"] ?? "";

            if (path == "/" || path == "/index.html")
            {
                if (!string.Equals(reqToken, _token, StringComparison.Ordinal))
                {
                    WriteText(ctx.Response, 403, "Forbidden", "text/plain; charset=utf-8");
                    return;
                }
                string html = File.Exists(_uiHtmlPath)
                    ? File.ReadAllText(_uiHtmlPath, Encoding.UTF8)
                    : "<html><body><h2>Gemini Shell Bridge Panel</h2><p>panel.html not found.</p></body></html>";
                html = html.Replace("__GSB_TOKEN__", _token);
                WriteText(ctx.Response, 200, html, "text/html; charset=utf-8");
                return;
            }

            if (!string.Equals(reqToken, _token, StringComparison.Ordinal))
            {
                WriteJson(ctx.Response, 403, "{\"ok\":false,\"error\":\"unauthorized\"}");
                return;
            }

            if (path == "/api/status" && method == "GET")
            {
                WriteJson(ctx.Response, 200, serializer.Serialize(BuildStatusSnapshot()));
                return;
            }

            if (path == "/api/i18n" && method == "GET")
            {
                var prefs = LoadPrefs();
                string reqLang = ctx.Request.QueryString["lang"];
                if (string.IsNullOrEmpty(reqLang) && prefs.ContainsKey("language"))
                    reqLang = Convert.ToString(prefs["language"]);
                string effectiveLang;
                var strings = L10nLoader.LoadStrings(_repoRoot, reqLang, out effectiveLang);
                WriteJson(ctx.Response, 200, serializer.Serialize(new Dictionary<string, object>
                {
                    { "ok", true },
                    { "language", string.IsNullOrEmpty(reqLang) ? "system" : reqLang },
                    { "effectiveLanguage", effectiveLang },
                    { "strings", strings }
                }));
                return;
            }

            if (path == "/api/preflight")
            {
                WriteJson(ctx.Response, 200, serializer.Serialize(Program.BuildPreflightReport(_dataDir)));
                return;
            }

            if (path == "/api/uia-dump")
            {
                var dumps = UiaSupport.DumpGeminiWindows(400, 16);
                var payload = new Dictionary<string, object>();
                payload["ok"] = true;
                payload["sessionId"] = UiaSupport.CurrentSessionId();
                payload["windowCount"] = dumps.Count;
                payload["windows"] = dumps;
                WriteJson(ctx.Response, 200, serializer.Serialize(payload));
                return;
            }

            if (path == "/api/helper/start" && method == "POST")
            {
                WriteJson(ctx.Response, 200, serializer.Serialize(StartOrRepairHelper()));
                return;
            }

            if (path == "/api/gemini/open" && method == "POST")
            {
                WriteJson(ctx.Response, 200, serializer.Serialize(OpenGeminiDesktop()));
                return;
            }

            if (path == "/api/prefs" && method == "POST")
            {
                var body = ReadJsonBody(ctx.Request, serializer);
                var prefs = LoadPrefs();
                if (body != null)
                {
                    foreach (var kv in body)
                        prefs[kv.Key] = kv.Value;
                }
                SaveJsonFile(GetPrefsPath(), prefs);
                ApplyPrefsSideEffects(prefs);
                WriteJson(ctx.Response, 200, serializer.Serialize(new Dictionary<string, object>
                {
                    { "ok", true },
                    { "prefs", prefs }
                }));
                return;
            }

            if (path == "/api/hooks-config" && method == "POST")
            {
                var body = ReadJsonBody(ctx.Request, serializer);
                var cfg = LoadHooksConfig();
                if (body != null)
                {
                    foreach (var kv in body)
                        cfg[kv.Key] = kv.Value;
                }
                SaveJsonFile(GetHooksConfigPath(), cfg);
                WriteJson(ctx.Response, 200, serializer.Serialize(new Dictionary<string, object>
                {
                    { "ok", true },
                    { "hooksConfig", cfg }
                }));
                return;
            }

            if (path == "/api/preregister" && method == "POST")
            {
                var body = ReadJsonBody(ctx.Request, serializer);
                WriteJson(ctx.Response, 200, serializer.Serialize(UpdatePreregisterFromRequest(body)));
                return;
            }

            if (path == "/api/remote/config" && method == "POST")
            {
                var body = ReadJsonBody(ctx.Request, serializer);
                WriteJson(ctx.Response, 200, serializer.Serialize(SaveRemoteConfigFromRequest(body)));
                return;
            }

            if (path == "/api/remote/start" && method == "POST")
            {
                WriteJson(ctx.Response, 200, serializer.Serialize(StartRemoteMcp(false)));
                return;
            }

            if (path == "/api/remote/stop" && method == "POST")
            {
                WriteJson(ctx.Response, 200, serializer.Serialize(StopRemoteMcp()));
                return;
            }

            if (path == "/api/remote/rotate" && method == "POST")
            {
                WriteJson(ctx.Response, 200, serializer.Serialize(StartRemoteMcp(true)));
                return;
            }

            if (path == "/api/remote/install-cloudflared" && method == "POST")
            {
                WriteJson(ctx.Response, 200, serializer.Serialize(BeginInstallCloudflared()));
                return;
            }

            if (path == "/api/sessions/scan" && method == "POST")
            {
                WriteJson(ctx.Response, 200, serializer.Serialize(ScanGeminiSessions()));
                return;
            }

            if (path == "/api/sessions/open" && method == "POST")
            {
                var body = ReadJsonBody(ctx.Request, serializer);
                string title = (body != null && body.ContainsKey("title")) ? Convert.ToString(body["title"]) : "";
                WriteJson(ctx.Response, 200, serializer.Serialize(OpenGeminiSessionByTitle(title)));
                return;
            }

            if (path == "/api/sessions/delete" && method == "POST")
            {
                var body = ReadJsonBody(ctx.Request, serializer);
                WriteJson(ctx.Response, 200, serializer.Serialize(StartDeleteSessions(body)));
                return;
            }

            if (path == "/api/sessions/delete-status" && method == "GET")
            {
                WriteJson(ctx.Response, 200, serializer.Serialize(GetDeleteSessionsStatus()));
                return;
            }

            if (path == "/api/sessions/delete-stop" && method == "POST")
            {
                WriteJson(ctx.Response, 200, serializer.Serialize(StopDeleteSessions()));
                return;
            }

            if (path == "/api/subagents/config" && method == "POST")
            {
                var body = ReadJsonBody(ctx.Request, serializer);
                var cfg = LoadAgentConfig();
                if (body != null)
                {
                    foreach (var kv in body)
                        cfg[kv.Key] = kv.Value;
                }
                SaveJsonFile(GetAgentConfigPath(), cfg);
                WriteJson(ctx.Response, 200, serializer.Serialize(new Dictionary<string, object>
                {
                    { "ok", true },
                    { "config", cfg }
                }));
                return;
            }

            if (path == "/api/subagents/harness" && method == "POST")
            {
                var body = ReadJsonBody(ctx.Request, serializer);
                string clientId = (body != null && body.ContainsKey("client")) ? Convert.ToString(body["client"]) : "";
                bool remove = body != null && body.ContainsKey("remove") && Convert.ToBoolean(body["remove"]);
                WriteJson(ctx.Response, 200, serializer.Serialize(ToggleSubagentHarness(clientId, remove)));
                return;
            }

            if (path == "/api/skill/action" && method == "POST")
            {
                var body = ReadJsonBody(ctx.Request, serializer);
                string kind = (body != null && body.ContainsKey("kind")) ? Convert.ToString(body["kind"]) : "gsb";
                string action = (body != null && body.ContainsKey("action")) ? Convert.ToString(body["action"]) : "content";
                WriteJson(ctx.Response, 200, serializer.Serialize(HandleSkillAction(kind, action)));
                return;
            }

            if (path == "/api/skill/content" && method == "GET")
            {
                WriteJson(ctx.Response, 200, serializer.Serialize(HandleSkillAction("gsb", "content")));
                return;
            }

            if (path == "/api/sync/skill" && method == "POST")
            {
                WriteJson(ctx.Response, 200, serializer.Serialize(GeminiSyncer.SyncGeminiSkill(_dataDir, ResolveSkillPath("gsb"))));
                return;
            }

            if (path == "/api/sync/remote-mcp" && method == "POST")
            {
                var body = ReadJsonBody(ctx.Request, serializer);
                string url = (body != null && body.ContainsKey("url")) ? Convert.ToString(body["url"]) : "";
                string serverName = (body != null && body.ContainsKey("serverName")) ? Convert.ToString(body["serverName"]) : "Gemini Shell Bridge Remote";
                if (string.IsNullOrEmpty(serverName))
                    serverName = "Gemini Shell Bridge Remote";
                if (string.IsNullOrEmpty(url))
                {
                    var st = ReadRunningRemoteState();
                    if (st != null && st.ContainsKey("mcp_url"))
                        url = Convert.ToString(st["mcp_url"]);
                }
                var res = GeminiSyncer.SyncRemoteMcp(url, serverName);
                if (res != null && res.ContainsKey("ok") && Convert.ToBoolean(res["ok"]))
                {
                    string syncedName = res.ContainsKey("serverName") ? Convert.ToString(res["serverName"]) : serverName;
                    AddDiscoveredRemoteMcps(new List<string> { syncedName }, true);
                }
                WriteJson(ctx.Response, 200, serializer.Serialize(res));
                return;
            }

            if (path == "/api/preregister/scan-remote" && method == "POST")
            {
                var res = GeminiSyncer.DiscoverRemoteMcps();
                if (res != null && res.ContainsKey("ok") && Convert.ToBoolean(res["ok"]) && res.ContainsKey("mcps") && res["mcps"] is IEnumerable)
                {
                    var found = new List<string>();
                    foreach (object item in (IEnumerable)res["mcps"])
                    {
                        string s = CleanMcpName(Convert.ToString(item));
                        if (!string.IsNullOrEmpty(s))
                            found.Add(s);
                    }
                    SetDiscoveredRemoteMcps(found);
                    res["preregister"] = LoadPreregister();
                }
                WriteJson(ctx.Response, 200, serializer.Serialize(res));
                return;
            }

            if (path == "/api/logs/open" && method == "POST")
            {
                var body = ReadJsonBody(ctx.Request, serializer);
                string target = (body != null && body.ContainsKey("target")) ? Convert.ToString(body["target"]) : "folder";
                bool ok = OpenLogTarget(target);
                WriteJson(ctx.Response, 200, serializer.Serialize(new Dictionary<string, object> { { "ok", ok } }));
                return;
            }

            if (path == "/api/open-url" && method == "POST")
            {
                var body = ReadJsonBody(ctx.Request, serializer);
                string targetUrl = (body != null && body.ContainsKey("url")) ? Convert.ToString(body["url"]) : "";
                bool ok = false;
                if (!string.IsNullOrEmpty(targetUrl) && (targetUrl.StartsWith("https://", StringComparison.OrdinalIgnoreCase) || targetUrl.StartsWith("http://", StringComparison.OrdinalIgnoreCase)))
                {
                    try
                    {
                        Process.Start(new ProcessStartInfo(targetUrl) { UseShellExecute = true });
                        ok = true;
                    }
                    catch { }
                }
                WriteJson(ctx.Response, 200, serializer.Serialize(new Dictionary<string, object> { { "ok", ok } }));
                return;
            }

            if (path == "/api/dispatch" && method == "POST")
            {
                var data = ReadJsonBody(ctx.Request, serializer);
                string prompt = data != null && data.ContainsKey("prompt") ? Convert.ToString(data["prompt"]) : "";
                bool newChat = data != null && data.ContainsKey("newChat") && Convert.ToBoolean(data["newChat"]);
                var wins = UiaSupport.FindGeminiWindows();
                bool ok = wins.Count > 0 && !string.IsNullOrEmpty(prompt) && UiaSupport.SendPromptToWindow(wins[0], prompt, newChat);
                WriteJson(ctx.Response, 200, serializer.Serialize(new Dictionary<string, object>
                {
                    { "ok", ok },
                    { "windowCount", wins.Count }
                }));
                return;
            }

            if (path == "/api/quit" && method == "POST")
            {
                WriteJson(ctx.Response, 200, "{\"ok\":true}");
                ThreadPool.QueueUserWorkItem(delegate
                {
                    Thread.Sleep(150);
                    try { Application.Exit(); } catch { }
                    Environment.Exit(0);
                });
                return;
            }

            WriteJson(ctx.Response, 404, "{\"ok\":false,\"error\":\"not_found\"}");
        }

        private Dictionary<string, object> BuildStatusSnapshot()
        {
            var prefs = LoadPrefs();
            var remoteCfg = LoadRemoteConfig();
            var remoteState = ReadRunningRemoteState();
            string cfPath = FindCloudflared();
            string pyPath = FindPythonExecutable();
            var helperInfo = CheckHelperStatus();

            int sessionId = UiaSupport.CurrentSessionId();
            var geminiProcs = UiaSupport.FindGeminiProcesses();
            var geminiWins = UiaSupport.FindGeminiWindows();
            bool uiaReady = sessionId > 0 && geminiWins.Count > 0;

            string gsbSkillPath = ResolveSkillPath("gsb");
            string agentSkillPath = ResolveSkillPath("gsb-agent");
            string cliPath = Path.Combine(_repoRoot, "src", "cli.py");

            bool remoteRunning = remoteState != null;
            string remoteMode = remoteRunning && remoteState.ContainsKey("mode")
                ? Convert.ToString(remoteState["mode"])
                : (remoteCfg.ContainsKey("mode") ? Convert.ToString(remoteCfg["mode"]) : "quick");
            string mcpUrl = remoteRunning && remoteState.ContainsKey("mcp_url")
                ? Convert.ToString(remoteState["mcp_url"])
                : "";
            string publicOrigin = remoteRunning && remoteState.ContainsKey("public_origin")
                ? Convert.ToString(remoteState["public_origin"])
                : "";
            string startedAt = remoteRunning && remoteState.ContainsKey("started_at")
                ? Convert.ToString(remoteState["started_at"])
                : "";

            bool approverRunning;
            lock (_stateLock)
            {
                approverRunning = _approver != null && _approverThread != null && _approverThread.IsAlive;
            }

            var snapshot = new Dictionary<string, object>();
            snapshot["ok"] = true;
            snapshot["version"] = Program.Version;
            snapshot["dataDir"] = _dataDir;
            snapshot["logDir"] = GetLogDir();
            snapshot["repoRoot"] = _repoRoot;
            snapshot["pythonPath"] = pyPath ?? "";

            snapshot["helper"] = helperInfo;
            snapshot["remote"] = new Dictionary<string, object>
            {
                { "running", remoteRunning },
                { "mode", remoteMode },
                { "mcpUrl", mcpUrl },
                { "publicOrigin", publicOrigin },
                { "startedAt", startedAt },
                { "cloudflaredInstalled", !string.IsNullOrEmpty(cfPath) },
                { "cloudflaredPath", cfPath ?? "" },
                { "installingCloudflared", _installingCloudflared },
                { "installStatus", _cloudflaredInstallStatus ?? "" },
                { "installError", _cloudflaredInstallError ?? "" },
                {
                    "config", new Dictionary<string, object>
                    {
                        { "mode", remoteCfg.ContainsKey("mode") ? Convert.ToString(remoteCfg["mode"]) : "quick" },
                        { "publicUrl", remoteCfg.ContainsKey("public_url") ? Convert.ToString(remoteCfg["public_url"]) : "" },
                        { "hasToken", remoteCfg.ContainsKey("tunnel_token") && !string.IsNullOrEmpty(Convert.ToString(remoteCfg["tunnel_token"])) },
                        { "port", remoteCfg.ContainsKey("port") ? Convert.ToInt32(remoteCfg["port"]) : 18765 }
                    }
                }
            };
            snapshot["uia"] = new Dictionary<string, object>
            {
                { "ready", uiaReady },
                { "sessionId", sessionId },
                { "interactiveSession", sessionId > 0 },
                { "geminiProcessCount", geminiProcs.Count },
                { "geminiWindowCount", geminiWins.Count },
                { "approverRunning", approverRunning }
            };
            var skillState = GeminiSyncer.ReadSkillLocalState(_dataDir, gsbSkillPath);
            skillState["agentSkillExists"] = File.Exists(agentSkillPath);
            skillState["agentSkillPath"] = agentSkillPath;
            snapshot["skill"] = skillState;
            snapshot["cli"] = new Dictionary<string, object>
            {
                { "available", File.Exists(cliPath) && !string.IsNullOrEmpty(pyPath) },
                { "path", cliPath }
            };
            snapshot["prefs"] = prefs;
            snapshot["preregister"] = LoadPreregister();
            snapshot["hooksConfig"] = LoadHooksConfig();
            snapshot["recentHookLogs"] = ReadRecentLogLines(Path.Combine(GetLogDir(), "approver.log"), 12);
            snapshot["subagents"] = new Dictionary<string, object>
            {
                { "harnesses", DetectExternalHarnesses() },
                { "config", LoadAgentConfig() }
            };
            return snapshot;
        }

        private Dictionary<string, object> HandleSkillAction(string kind, string action)
        {
            string skillPath = ResolveSkillPath(kind);
            if (!File.Exists(skillPath))
            {
                return new Dictionary<string, object>
                {
                    { "ok", false },
                    { "error", "未找到 " + skillPath }
                };
            }
            if (action == "open")
            {
                try
                {
                    Process.Start(new ProcessStartInfo(skillPath) { UseShellExecute = true });
                    return new Dictionary<string, object> { { "ok", true }, { "path", skillPath } };
                }
                catch (Exception ex)
                {
                    return new Dictionary<string, object> { { "ok", false }, { "error", ex.Message } };
                }
            }
            if (action == "reveal")
            {
                try
                {
                    Process.Start("explorer.exe", string.Format("/select,\"{0}\"", skillPath));
                    return new Dictionary<string, object> { { "ok", true }, { "path", skillPath } };
                }
                catch (Exception ex)
                {
                    return new Dictionary<string, object> { { "ok", false }, { "error", ex.Message } };
                }
            }
            return new Dictionary<string, object>
            {
                { "ok", true },
                { "path", skillPath },
                { "content", File.ReadAllText(skillPath, Encoding.UTF8) }
            };
        }

        private List<Dictionary<string, object>> DetectExternalHarnesses()
        {
            string home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            string sharedSkill = Path.Combine(home, ".agents", "skills", "gsb-agent", "SKILL.md");
            bool sharedSkillInstalled = File.Exists(sharedSkill);

            var defs = new[]
            {
                new[] { "claude", "Claude Code", Path.Combine(home, ".claude"), Path.Combine(home, ".claude", "skills", "gsb-agent", "SKILL.md"), "claude.exe" },
                new[] { "codex", "Codex CLI", Path.Combine(home, ".codex"), sharedSkill, "codex.exe" },
                new[] { "cursor", "Cursor", Path.Combine(home, ".cursor"), Path.Combine(home, ".cursor", "skills", "gsb-agent", "SKILL.md"), "cursor.exe" },
                new[] { "opencode", "OpenCode", Path.Combine(home, ".config", "opencode"), sharedSkill, "opencode.exe" },
                new[] { "windsurf", "Windsurf", Path.Combine(home, ".codeium", "windsurf"), sharedSkill, "windsurf.exe" },
                new[] { "gemini_cli", "Gemini CLI", Path.Combine(home, ".gemini"), Path.Combine(home, ".gemini", "skills", "gsb-agent", "SKILL.md"), "gemini.exe" }
            };

            var list = new List<Dictionary<string, object>>();
            for (int i = 0; i < defs.Length; i++)
            {
                string id = defs[i][0];
                string name = defs[i][1];
                string cfgDir = defs[i][2];
                string skillTarget = defs[i][3];
                string binName = defs[i][4];

                bool detected = Directory.Exists(cfgDir) || !string.IsNullOrEmpty(FindInPath(binName));
                bool skillInstalled = File.Exists(skillTarget) || (skillTarget == sharedSkill && sharedSkillInstalled);
                list.Add(new Dictionary<string, object>
                {
                    { "id", id },
                    { "name", name },
                    { "detected", detected },
                    { "registered", skillInstalled },
                    { "skillPath", skillTarget }
                });
            }
            return list;
        }

        private Dictionary<string, object> ToggleSubagentHarness(string clientId, bool remove)
        {
            string srcSkill = ResolveSkillPath("gsb-agent");
            if (!remove && !File.Exists(srcSkill))
            {
                return new Dictionary<string, object> { { "ok", false }, { "error", "未找到 skills\\gsb-agent\\SKILL.md" } };
            }
            var harnesses = DetectExternalHarnesses();
            int affected = 0;
            for (int i = 0; i < harnesses.Count; i++)
            {
                var h = harnesses[i];
                string id = Convert.ToString(h["id"]);
                bool detected = Convert.ToBoolean(h["detected"]);
                if (!string.IsNullOrEmpty(clientId) && !string.Equals(id, clientId, StringComparison.OrdinalIgnoreCase))
                    continue;
                if (string.IsNullOrEmpty(clientId) && !detected)
                    continue;

                string target = Convert.ToString(h["skillPath"]);
                try
                {
                    if (remove)
                    {
                        if (File.Exists(target))
                        {
                            File.Delete(target);
                            affected++;
                        }
                    }
                    else
                    {
                        string dir = Path.GetDirectoryName(target);
                        if (!string.IsNullOrEmpty(dir))
                            Directory.CreateDirectory(dir);
                        File.Copy(srcSkill, target, true);
                        affected++;
                    }
                }
                catch (Exception ex)
                {
                    return new Dictionary<string, object> { { "ok", false }, { "error", ex.Message } };
                }
            }
            return new Dictionary<string, object> { { "ok", true }, { "affected", affected } };
        }

        private Dictionary<string, object> CheckHelperStatus()
        {
            string sockPath = Path.Combine(_dataDir, "exec.sock");
            bool running = false;
            int pid = 0;
            int port = 0;
            if (File.Exists(sockPath))
            {
                try
                {
                    var serializer = new JavaScriptSerializer();
                    var data = serializer.Deserialize<Dictionary<string, object>>(File.ReadAllText(sockPath, Encoding.UTF8));
                    if (data != null)
                    {
                        if (data.ContainsKey("pid"))
                            pid = Convert.ToInt32(data["pid"]);
                        if (data.ContainsKey("port"))
                            port = Convert.ToInt32(data["port"]);
                        if (port > 0 && IsTcpPortOpen(port))
                            running = true;
                        else if (pid > 0 && IsPidAlive(pid) && port <= 0)
                            running = true;
                    }
                }
                catch { }
            }
            return new Dictionary<string, object>
            {
                { "running", running },
                { "pid", pid },
                { "port", port },
                { "endpointFile", sockPath }
            };
        }

        private static bool IsTcpPortOpen(int port)
        {
            if (port <= 0 || port > 65535)
                return false;
            try
            {
                using (var client = new TcpClient())
                {
                    IAsyncResult ar = client.BeginConnect("127.0.0.1", port, null, null);
                    if (!ar.AsyncWaitHandle.WaitOne(250, false))
                        return false;
                    client.EndConnect(ar);
                    return true;
                }
            }
            catch
            {
                return false;
            }
        }

        private Dictionary<string, object> StartOrRepairHelper()
        {
            var cur = CheckHelperStatus();
            if ((bool)cur["running"])
            {
                cur["ok"] = true;
                return cur;
            }
            string py = FindPythonExecutable();
            string script = Path.Combine(_repoRoot, "src", "bridge_helper.py");
            if (string.IsNullOrEmpty(py) || !File.Exists(script))
            {
                return new Dictionary<string, object>
                {
                    { "ok", false },
                    { "running", false },
                    { "error", "未找到 Python 或 src\\bridge_helper.py" }
                };
            }
            try
            {
                var psi = new ProcessStartInfo(py, string.Format("\"{0}\"", script));
                psi.WorkingDirectory = _repoRoot;
                psi.UseShellExecute = false;
                psi.CreateNoWindow = true;
                Process.Start(psi);
            }
            catch (Exception ex)
            {
                return new Dictionary<string, object>
                {
                    { "ok", false },
                    { "running", false },
                    { "error", ex.Message }
                };
            }

            for (int i = 0; i < 20; i++)
            {
                Thread.Sleep(200);
                var next = CheckHelperStatus();
                if ((bool)next["running"])
                {
                    next["ok"] = true;
                    return next;
                }
            }
            return new Dictionary<string, object>
            {
                { "ok", false },
                { "running", false },
                { "error", "启动本地终端服务超时，请查看 helper.log" }
            };
        }

        private Dictionary<string, object> OpenGeminiDesktop()
        {
            var wins = UiaSupport.FindGeminiWindows();
            if (wins.Count > 0)
            {
                UiaSupport.FocusWindow(wins[0]);
                return new Dictionary<string, object> { { "ok", true }, { "focused", true } };
            }

            string localApp = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            string googleGeminiDir = Path.Combine(localApp, "Google", "Gemini");
            var candidates = new List<string>();
            if (Directory.Exists(googleGeminiDir))
            {
                try
                {
                    string[] appDirs = Directory.GetDirectories(googleGeminiDir, "app-*");
                    Array.Sort(appDirs);
                    Array.Reverse(appDirs);
                    for (int i = 0; i < appDirs.Length; i++)
                    {
                        candidates.Add(Path.Combine(appDirs[i], "Gemini.exe"));
                        candidates.Add(Path.Combine(appDirs[i], "GeminiAppLauncher.exe"));
                    }
                }
                catch { }
                candidates.Add(Path.Combine(googleGeminiDir, "Gemini.exe"));
                candidates.Add(Path.Combine(googleGeminiDir, "GeminiAppLauncher.exe"));
            }
            candidates.Add(Path.Combine(localApp, "Programs", "Gemini", "Gemini.exe"));
            candidates.Add(Path.Combine(localApp, "Gemini", "Gemini.exe"));
            candidates.Add(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "Google", "Gemini", "Gemini.exe"));

            for (int i = 0; i < candidates.Count; i++)
            {
                if (File.Exists(candidates[i]))
                {
                    try
                    {
                        Process.Start(new ProcessStartInfo(candidates[i]) { UseShellExecute = true });
                        return new Dictionary<string, object> { { "ok", true }, { "path", candidates[i] } };
                    }
                    catch { }
                }
            }
            try
            {
                Process.Start(new ProcessStartInfo("https://gemini.google.com") { UseShellExecute = true });
                return new Dictionary<string, object> { { "ok", true }, { "fallbackWeb", true } };
            }
            catch (Exception ex)
            {
                return new Dictionary<string, object> { { "ok", false }, { "error", ex.Message } };
            }
        }

        private Dictionary<string, object> SaveRemoteConfigFromRequest(Dictionary<string, object> body)
        {
            var cfg = LoadRemoteConfig();
            if (body != null)
            {
                if (body.ContainsKey("mode"))
                {
                    string m = Convert.ToString(body["mode"]);
                    if (m == "quick" || m == "fixed")
                        cfg["mode"] = m;
                }
                if (body.ContainsKey("publicUrl"))
                    cfg["public_url"] = Convert.ToString(body["publicUrl"]).Trim().TrimEnd('/');
                if (body.ContainsKey("tunnelToken"))
                {
                    string rawToken = ExtractCloudflaredToken(Convert.ToString(body["tunnelToken"]));
                    if (!string.IsNullOrEmpty(rawToken))
                        cfg["tunnel_token"] = rawToken;
                }
                if (body.ContainsKey("port"))
                {
                    int p;
                    if (int.TryParse(Convert.ToString(body["port"]), out p) && p > 0 && p <= 65535)
                        cfg["port"] = p;
                }
            }
            SaveJsonFile(GetRemoteConfigPath(), cfg);
            return new Dictionary<string, object> { { "ok", true } };
        }

        private static string ExtractCloudflaredToken(string raw)
        {
            if (string.IsNullOrEmpty(raw))
                return "";
            string trimmed = raw.Trim();
            Match m = Regex.Match(trimmed, @"--token\s+([A-Za-z0-9_\-\.=]+)");
            if (m.Success)
                return m.Groups[1].Value;
            return trimmed;
        }

        private Dictionary<string, object> StartRemoteMcp(bool rotateSecret)
        {
            var helperRes = StartOrRepairHelper();
            if (!(bool)helperRes["ok"])
            {
                return new Dictionary<string, object>
                {
                    { "ok", false },
                    { "error", "本地终端服务未就绪：" + (helperRes.ContainsKey("error") ? Convert.ToString(helperRes["error"]) : "") }
                };
            }

            string cf = FindCloudflared();
            if (string.IsNullOrEmpty(cf))
            {
                return new Dictionary<string, object>
                {
                    { "ok", false },
                    { "error", "未检测到 cloudflared，请先点击「一键安装」" }
                };
            }

            string py = FindPythonExecutable();
            string script = Path.Combine(_repoRoot, "src", "bridge_http.py");
            if (string.IsNullOrEmpty(py) || !File.Exists(script))
            {
                return new Dictionary<string, object>
                {
                    { "ok", false },
                    { "error", "未找到 Python 或 src\\bridge_http.py" }
                };
            }

            StopRemoteMcp();

            var cfg = LoadRemoteConfig();
            string mode = cfg.ContainsKey("mode") ? Convert.ToString(cfg["mode"]) : "quick";
            if (mode != "fixed")
                mode = "quick";
            string secret = cfg.ContainsKey("secret") ? Convert.ToString(cfg["secret"]) : "";
            if (rotateSecret || string.IsNullOrEmpty(secret))
            {
                secret = GenerateUrlSafeSecret();
                cfg["secret"] = secret;
                SaveJsonFile(GetRemoteConfigPath(), cfg);
            }

            string publicUrl = cfg.ContainsKey("public_url") ? Convert.ToString(cfg["public_url"]).Trim().TrimEnd('/') : "";
            string tunnelToken = cfg.ContainsKey("tunnel_token") ? Convert.ToString(cfg["tunnel_token"]).Trim() : "";
            int port = cfg.ContainsKey("port") ? Convert.ToInt32(cfg["port"]) : 18765;

            if (mode == "fixed")
            {
                if (string.IsNullOrEmpty(publicUrl) || string.IsNullOrEmpty(tunnelToken))
                {
                    return new Dictionary<string, object>
                    {
                        { "ok", false },
                        { "error", "固定域名模式需要先填写公网域名与 Tunnel Token 并保存" }
                    };
                }
            }

            var argList = new List<string>();
            argList.Add(string.Format("\"{0}\"", script));
            argList.Add("--mode");
            argList.Add(mode);
            if (mode == "fixed")
            {
                argList.Add("--port");
                argList.Add(port.ToString());
                argList.Add("--url");
                argList.Add(string.Format("\"{0}\"", publicUrl));
            }

            Process gwProc = null;
            try
            {
                var psi = new ProcessStartInfo(py, string.Join(" ", argList.ToArray()));
                psi.WorkingDirectory = _repoRoot;
                psi.UseShellExecute = false;
                psi.CreateNoWindow = true;
                psi.EnvironmentVariables["GSB_REMOTE_SECRET"] = secret;
                psi.EnvironmentVariables["PYTHONUTF8"] = "1";
                if (mode == "fixed" && !string.IsNullOrEmpty(tunnelToken))
                    psi.EnvironmentVariables["GSB_REMOTE_TUNNEL_TOKEN"] = tunnelToken;
                gwProc = Process.Start(psi);
            }
            catch (Exception ex)
            {
                return new Dictionary<string, object> { { "ok", false }, { "error", ex.Message } };
            }

            for (int i = 0; i < 90; i++)
            {
                Thread.Sleep(400);
                var st = ReadRunningRemoteState();
                if (st != null && st.ContainsKey("mcp_url") && !string.IsNullOrEmpty(Convert.ToString(st["mcp_url"])))
                {
                    return new Dictionary<string, object>
                    {
                        { "ok", true },
                        { "mode", Convert.ToString(st["mode"]) },
                        { "mcpUrl", Convert.ToString(st["mcp_url"]) }
                    };
                }
                if (gwProc != null && gwProc.HasExited)
                {
                    return new Dictionary<string, object>
                    {
                        { "ok", false },
                        { "error", "远程网关提前退出 (exit=" + gwProc.ExitCode + ")，请查看远程访问日志" }
                    };
                }
            }

            return new Dictionary<string, object>
            {
                { "ok", false },
                { "error", "等待远程隧道就绪超时（请检查网络或查看远程访问日志）" }
            };
        }

        private Dictionary<string, object> StopRemoteMcp()
        {
            string statePath = GetRemoteStatePath();
            if (File.Exists(statePath))
            {
                try
                {
                    var serializer = new JavaScriptSerializer();
                    var st = serializer.Deserialize<Dictionary<string, object>>(File.ReadAllText(statePath, Encoding.UTF8));
                    if (st != null)
                    {
                        if (st.ContainsKey("pid") && st["pid"] != null)
                            KillPidQuietly(Convert.ToInt32(st["pid"]));
                        if (st.ContainsKey("tunnel_pid") && st["tunnel_pid"] != null)
                            KillPidQuietly(Convert.ToInt32(st["tunnel_pid"]));
                    }
                }
                catch { }
                try { File.Delete(statePath); } catch { }
            }
            return new Dictionary<string, object> { { "ok", true } };
        }

        private Dictionary<string, object> BeginInstallCloudflared()
        {
            string existing = FindCloudflared();
            if (!string.IsNullOrEmpty(existing))
            {
                return new Dictionary<string, object>
                {
                    { "ok", true },
                    { "alreadyInstalled", true },
                    { "path", existing }
                };
            }

            if (_installingCloudflared)
            {
                return new Dictionary<string, object>
                {
                    { "ok", true },
                    { "installing", true }
                };
            }

            _installingCloudflared = true;
            _cloudflaredInstallError = "";
            _cloudflaredInstallStatus = "正在从 Cloudflare 官方下载 cloudflared-windows-amd64.exe...";

            ThreadPool.QueueUserWorkItem(delegate
            {
                string binDir = Path.Combine(_dataDir, "bin");
                string targetExe = Path.Combine(binDir, "cloudflared.exe");
                string tmpExe = targetExe + ".tmp";
                try
                {
                    Directory.CreateDirectory(binDir);
                    ServicePointManager.SecurityProtocol = (SecurityProtocolType)3072 | (SecurityProtocolType)768;
                    string downloadUrl = "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-windows-amd64.exe";
                    using (var wc = new WebClient())
                    {
                        wc.Headers.Add("User-Agent", "GeminiShellBridge/" + Program.Version);
                        wc.DownloadFile(downloadUrl, tmpExe);
                    }
                    var fi = new FileInfo(tmpExe);
                    if (!fi.Exists || fi.Length < 5 * 1024 * 1024)
                        throw new InvalidOperationException("下载的文件不完整");

                    if (File.Exists(targetExe))
                        File.Delete(targetExe);
                    File.Move(tmpExe, targetExe);
                    _cloudflaredInstallStatus = "安装完成";
                    _cloudflaredInstallError = "";
                }
                catch (Exception ex)
                {
                    try { if (File.Exists(tmpExe)) File.Delete(tmpExe); } catch { }
                    // Fallback to winget if GitHub direct download fails
                    string winget = FindInPath("winget.exe");
                    if (!string.IsNullOrEmpty(winget))
                    {
                        _cloudflaredInstallStatus = "直连下载受阻，正在通过 winget 安装 Cloudflare.cloudflared...";
                        try
                        {
                            var psi = new ProcessStartInfo(winget, "install --id Cloudflare.cloudflared -e --accept-source-agreements --accept-package-agreements");
                            psi.UseShellExecute = false;
                            psi.CreateNoWindow = true;
                            var proc = Process.Start(psi);
                            if (proc != null)
                                proc.WaitForExit(120000);
                            if (!string.IsNullOrEmpty(FindCloudflared()))
                            {
                                _cloudflaredInstallStatus = "安装完成 (winget)";
                                _cloudflaredInstallError = "";
                                _installingCloudflared = false;
                                return;
                            }
                        }
                        catch { }
                    }
                    _cloudflaredInstallError = ex.Message;
                    _cloudflaredInstallStatus = "";
                }
                finally
                {
                    _installingCloudflared = false;
                }
            });

            return new Dictionary<string, object>
            {
                { "ok", true },
                { "installing", true }
            };
        }

        private static readonly HashSet<string> ChromeNoiseLabels = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
        {
            "Minimize", "Maximize", "Restore", "Close", "最小化", "最大化", "还原", "关闭",
            "New chat", "新建对话", "发起新对话", "开启临时对话", "Settings", "设置", "Settings & help", "设置和帮助",
            "Menu", "主菜单", "菜单", "Search", "搜索", "搜索对话内容", "Search for chats", "Gems", "Activity", "Help", "帮助",
            "关闭边栏", "打开边栏", "隐藏边栏", "显示边栏", "Close sidebar", "Open sidebar", "Collapse menu", "Expand menu",
            "已安排", "Scheduled", "更多选项", "More options", "自定义", "Customize", "新建笔记本", "New notebook",
            "打开笔记本操作菜单", "展开“笔记本”", "收起“笔记本”", "笔记本", "Notebooks", "Gemini", "Google Gemini",
            "任务", "Tasks", "我的内容", "My stuff", "升级", "Upgrade", "发送", "Send", "停止", "Stop", "添加文件", "Add files",
            "麦克风", "Microphone", "工具", "Tools", "模型", "Model"
        };

        private static bool IsSessionChromeNoise(string name)
        {
            if (string.IsNullOrEmpty(name))
                return true;
            if (ChromeNoiseLabels.Contains(name))
                return true;
            if (name.StartsWith("打开笔记本", StringComparison.Ordinal) ||
                name.StartsWith("展开“", StringComparison.Ordinal) ||
                name.StartsWith("收起“", StringComparison.Ordinal) ||
                name.StartsWith("展开/收起", StringComparison.Ordinal) ||
                name.StartsWith("Gemini – ", StringComparison.Ordinal) ||
                name.StartsWith("Gemini - ", StringComparison.Ordinal) ||
                name.StartsWith("Open notebook", StringComparison.OrdinalIgnoreCase) ||
                name.StartsWith("More options", StringComparison.OrdinalIgnoreCase) ||
                name.EndsWith("操作菜单", StringComparison.Ordinal) ||
                name.EndsWith("选项", StringComparison.Ordinal))
            {
                return true;
            }
            return false;
        }

        private Dictionary<string, object> ScanGeminiSessions()
        {
            var dumps = UiaSupport.DumpGeminiWindows(1400, 26);
            var sessions = new List<Dictionary<string, object>>();
            for (int w = 0; w < dumps.Count; w++)
            {
                UiaWindowDump win = dumps[w];
                if (win == null || win.nodes == null)
                    continue;
                string winTitle = (win.title ?? "").Trim();
                var pinnedYs = new List<int>();
                for (int i = 0; i < win.nodes.Count; i++)
                {
                    UiaNodeInfo n = win.nodes[i];
                    if (n == null || n.offscreen || n.rect == null || n.rect.Length < 4)
                        continue;
                    string nm = (n.name ?? "").Trim();
                    string ct = n.controlType ?? "";
                    if (ct.IndexOf("Image", StringComparison.OrdinalIgnoreCase) >= 0 &&
                        (nm.IndexOf("固定的对话", StringComparison.Ordinal) >= 0 ||
                         nm.IndexOf("Pinned", StringComparison.OrdinalIgnoreCase) >= 0))
                    {
                        pinnedYs.Add(n.rect[1] + n.rect[3] / 2);
                    }
                }

                int scanStart = 0;
                int scanEnd = win.nodes.Count;
                for (int i = 0; i < win.nodes.Count; i++)
                {
                    UiaNodeInfo n = win.nodes[i];
                    if (n == null || n.offscreen)
                        continue;
                    string nm = (n.name ?? "").Trim();
                    string ct = n.controlType ?? "";
                    if ((ct.IndexOf("Group", StringComparison.OrdinalIgnoreCase) >= 0 ||
                         ct.IndexOf("List", StringComparison.OrdinalIgnoreCase) >= 0 ||
                         ct.IndexOf("Region", StringComparison.OrdinalIgnoreCase) >= 0) &&
                        (string.Equals(nm, "近期对话", StringComparison.Ordinal) ||
                         string.Equals(nm, "Recent", StringComparison.OrdinalIgnoreCase) ||
                         string.Equals(nm, "Recent chats", StringComparison.OrdinalIgnoreCase) ||
                         string.Equals(nm, "Chats", StringComparison.OrdinalIgnoreCase)))
                    {
                        scanStart = i + 1;
                        int baseDepth = n.depth;
                        int j = scanStart;
                        while (j < win.nodes.Count && win.nodes[j] != null && win.nodes[j].depth > baseDepth)
                            j++;
                        scanEnd = j;
                        break;
                    }
                }

                var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                for (int i = scanStart; i < scanEnd; i++)
                {
                    UiaNodeInfo n = win.nodes[i];
                    if (n == null || n.offscreen)
                        continue;
                    string name = (n.name ?? "").Trim();
                    string ct = n.controlType ?? "";
                    if (name.Length < 2 || name.Length > 120)
                        continue;
                    if (IsSessionChromeNoise(name))
                        continue;

                    bool isCandidate =
                        ct.IndexOf("ListItem", StringComparison.OrdinalIgnoreCase) >= 0 ||
                        ct.IndexOf("TreeItem", StringComparison.OrdinalIgnoreCase) >= 0 ||
                        ct.IndexOf("Hyperlink", StringComparison.OrdinalIgnoreCase) >= 0;

                    if (isCandidate && seen.Add(name))
                    {
                        bool isPinned = name.IndexOf("Pinned", StringComparison.OrdinalIgnoreCase) >= 0 || name.IndexOf("置顶", StringComparison.Ordinal) >= 0;
                        if (!isPinned && n.rect != null && n.rect.Length >= 4 && pinnedYs.Count > 0)
                        {
                            int cy = n.rect[1] + n.rect[3] / 2;
                            for (int p = 0; p < pinnedYs.Count; p++)
                            {
                                if (Math.Abs(pinnedYs[p] - cy) <= 20)
                                {
                                    isPinned = true;
                                    break;
                                }
                            }
                        }
                        bool isSub = name.IndexOf("[gsb", StringComparison.OrdinalIgnoreCase) >= 0;
                        bool isCurrent = !string.IsNullOrEmpty(winTitle) &&
                            (string.Equals(winTitle, name, StringComparison.OrdinalIgnoreCase) ||
                             winTitle.IndexOf(name, StringComparison.OrdinalIgnoreCase) >= 0);
                        int idx = sessions.Count;
                        sessions.Add(new Dictionary<string, object>
                        {
                            { "id", "win_" + idx },
                            { "sidebarIndex", idx },
                            { "title", name },
                            { "status", "idle" },
                            { "isPinned", isPinned },
                            { "isGsbSubagent", isSub },
                            { "isCurrent", isCurrent }
                        });
                    }
                }
            }
            return new Dictionary<string, object>
            {
                { "ok", true },
                { "windowCount", dumps.Count },
                { "sessions", sessions }
            };
        }

        private Dictionary<string, object> StartDeleteSessions(Dictionary<string, object> body)
        {
            var titles = new List<string>();
            if (body != null && body.ContainsKey("titles") && body["titles"] is IEnumerable)
            {
                foreach (object item in (IEnumerable)body["titles"])
                {
                    string s = (Convert.ToString(item) ?? "").Trim();
                    if (!string.IsNullOrEmpty(s))
                        titles.Add(s);
                }
            }
            if (titles.Count == 0)
                return new Dictionary<string, object> { { "ok", false }, { "error", "未选择任何会话" } };

            bool syncMode = body != null && body.ContainsKey("sync") && body["sync"] != null && Convert.ToBoolean(body["sync"]);

            lock (_deleteLock)
            {
                if (_deletingSessions)
                    return new Dictionary<string, object> { { "ok", false }, { "error", "正在批量删除会话，请稍候" } };
                _deletingSessions = true;
                _cancelDeleteSessions = false;
                _deleteTotal = titles.Count;
                _deleteCompleted = 0;
                _deleteCurrentTitle = titles[0];
                _deleteLastResult = null;
            }

            if (syncMode)
            {
                try
                {
                    var res = GeminiSyncer.DeleteSessions(
                        titles,
                        delegate { return _cancelDeleteSessions; },
                        delegate(int completed, int total, string title, bool ok)
                        {
                            lock (_deleteLock)
                            {
                                _deleteCompleted = completed;
                                _deleteTotal = total;
                                _deleteCurrentTitle = title ?? "";
                            }
                        });
                    lock (_deleteLock)
                    {
                        _deleteLastResult = res;
                        _deletingSessions = false;
                    }
                    return res;
                }
                catch (Exception ex)
                {
                    lock (_deleteLock) { _deletingSessions = false; }
                    return new Dictionary<string, object> { { "ok", false }, { "error", ex.Message } };
                }
            }

            var worker = new Thread(new ThreadStart(delegate
            {
                try
                {
                    var res = GeminiSyncer.DeleteSessions(
                        titles,
                        delegate { return _cancelDeleteSessions; },
                        delegate(int completed, int total, string title, bool ok)
                        {
                            lock (_deleteLock)
                            {
                                _deleteCompleted = completed;
                                _deleteTotal = total;
                                _deleteCurrentTitle = title ?? "";
                            }
                        });
                    lock (_deleteLock)
                    {
                        _deleteLastResult = res;
                        _deletingSessions = false;
                    }
                }
                catch (Exception ex)
                {
                    lock (_deleteLock)
                    {
                        _deleteLastResult = new Dictionary<string, object> { { "ok", false }, { "error", ex.Message } };
                        _deletingSessions = false;
                    }
                }
            }));
            worker.IsBackground = true;
            worker.Start();

            return new Dictionary<string, object>
            {
                { "ok", true },
                { "started", true },
                { "total", titles.Count }
            };
        }

        private Dictionary<string, object> GetDeleteSessionsStatus()
        {
            lock (_deleteLock)
            {
                return new Dictionary<string, object>
                {
                    { "ok", true },
                    { "running", _deletingSessions },
                    { "cancelling", _cancelDeleteSessions },
                    { "total", _deleteTotal },
                    { "completed", _deleteCompleted },
                    { "currentTitle", _deleteCurrentTitle ?? "" },
                    { "lastResult", _deleteLastResult }
                };
            }
        }

        private Dictionary<string, object> StopDeleteSessions()
        {
            lock (_deleteLock)
            {
                _cancelDeleteSessions = true;
            }
            return new Dictionary<string, object> { { "ok", true } };
        }

        private Dictionary<string, object> OpenGeminiSessionByTitle(string title)
        {
            if (string.IsNullOrEmpty(title))
                return new Dictionary<string, object> { { "ok", false }, { "error", "empty title" } };
            var wins = UiaSupport.FindGeminiWindows();
            if (wins.Count == 0)
                return new Dictionary<string, object> { { "ok", false }, { "error", "Gemini 桌面端未运行" } };

            UiaSupport.FocusWindow(wins[0]);
            AutomationElement doc = UiaSupport.FindGeminiDocument(wins[0]);
            AutomationElement target = UiaSupport.FindFirstMatching(doc, delegate(AutomationElement el)
            {
                try
                {
                    return string.Equals((el.Current.Name ?? "").Trim(), title, StringComparison.OrdinalIgnoreCase);
                }
                catch { return false; }
            }, 1200);

            bool ok = target != null && UiaSupport.TryInvoke(target);
            return new Dictionary<string, object> { { "ok", ok } };
        }

        private bool OpenLogTarget(string target)
        {
            string logDir = GetLogDir();
            try { Directory.CreateDirectory(logDir); } catch { }
            string path = logDir;
            if (target == "audit")
                path = Path.Combine(logDir, "audit.jsonl");
            else if (target == "helper")
                path = Path.Combine(logDir, "helper.log");
            else if (target == "remote")
                path = Path.Combine(logDir, "remote.log");
            else if (target == "app")
                path = Path.Combine(logDir, "approver.log");

            try
            {
                if (path != logDir && !File.Exists(path))
                    File.WriteAllText(path, "", Encoding.UTF8);
                Process.Start(new ProcessStartInfo(path) { UseShellExecute = true });
                return true;
            }
            catch
            {
                return false;
            }
        }


        private static List<string> ReadRecentLogLines(string filePath, int maxLines)
        {
            var result = new List<string>();
            if (!File.Exists(filePath))
                return result;
            try
            {
                string[] lines = File.ReadAllLines(filePath, Encoding.UTF8);
                int start = Math.Max(0, lines.Length - maxLines);
                for (int i = lines.Length - 1; i >= start; i--)
                {
                    string line = lines[i].Trim();
                    if (!string.IsNullOrEmpty(line))
                        result.Add(line);
                }
            }
            catch { }
            return result;
        }

        private void ApplyPrefsSideEffects(Dictionary<string, object> prefs)
        {
            bool autoApprove = !prefs.ContainsKey("autoApprove") || Convert.ToBoolean(prefs["autoApprove"]);
            bool preventSleep = prefs.ContainsKey("preventSleep") && Convert.ToBoolean(prefs["preventSleep"]);

            lock (_stateLock)
            {
                if (autoApprove)
                {
                    if (_approver == null || _approverThread == null || !_approverThread.IsAlive)
                    {
                        var eng = new ApproverEngine(_dataDir, _mediaRoot);
                        if (eng.AcquireSingleInstance())
                        {
                            _approver = eng;
                            _approverThread = new Thread(new ThreadStart(delegate
                            {
                                try { eng.RunLoop(); }
                                catch { }
                            }));
                            _approverThread.IsBackground = true;
                            _approverThread.Start();
                        }
                        else
                        {
                            eng.Dispose();
                        }
                    }
                }
                else
                {
                    StopApproverLocked();
                }
            }

            try
            {
                SetThreadExecutionState(preventSleep ? (ES_CONTINUOUS | ES_SYSTEM_REQUIRED) : ES_CONTINUOUS);
            }
            catch { }
        }

        private void StopApproverLocked()
        {
            if (_approver != null)
            {
                try { _approver.RequestStop(); } catch { }
                try { _approver.Dispose(); } catch { }
                _approver = null;
            }
            _approverThread = null;
        }

        private Dictionary<string, object> LoadPrefs()
        {
            var def = new Dictionary<string, object>
            {
                { "autoApprove", true },
                { "preventSleep", false },
                { "language", "system" }
            };
            var loaded = LoadJsonFile(GetPrefsPath());
            if (loaded != null)
            {
                foreach (var kv in loaded)
                    def[kv.Key] = kv.Value;
            }
            return def;
        }

        private Dictionary<string, object> LoadHooksConfig()
        {
            var def = new Dictionary<string, object>
            {
                { "hooksEnabled", true },
                { "maxConsecutiveAutoTurns", 8 },
                { "reattachEnabled", true },
                { "wakeEnabled", true },
                { "wakeAllowMidTurn", false }
            };
            var loaded = LoadJsonFile(GetHooksConfigPath());
            if (loaded != null)
            {
                foreach (var kv in loaded)
                    def[kv.Key] = kv.Value;
            }
            return def;
        }

        private Dictionary<string, object> LoadAgentConfig()
        {
            var def = new Dictionary<string, object>
            {
                { "defaultModel", "" },
                { "defaultCleanup", "ttl:30m" },
                { "autoGcEnabled", true },
                { "cleanupIdleSeconds", 180 }
            };
            var loaded = LoadJsonFile(GetAgentConfigPath());
            if (loaded != null)
            {
                foreach (var kv in loaded)
                    def[kv.Key] = kv.Value;
            }
            return def;
        }

        private Dictionary<string, object> LoadRemoteConfig()
        {
            var loaded = LoadJsonFile(GetRemoteConfigPath());
            return loaded ?? new Dictionary<string, object>();
        }

        private static string CleanMcpName(string raw)
        {
            string s = (raw ?? "").Trim();
            while (s.StartsWith("@", StringComparison.Ordinal))
                s = s.Substring(1).Trim();
            return s;
        }

        private void NotifyApproverPreregisterChanged()
        {
            lock (_stateLock)
            {
                if (_approver != null)
                {
                    try { _approver.RefreshPrefillState(); } catch { }
                }
            }
        }

        private Dictionary<string, object> LoadPreregisterDisk()
        {
            bool enabled = true;
            string mode = "smart";
            bool prefillSkill = true;
            var mcps = new List<Dictionary<string, object>>();
            var discovered = new List<string>();
            var seenMcp = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            var seenDisc = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

            var loaded = LoadJsonFile(GetPreregisterPath());
            if (loaded != null)
            {
                if (loaded.ContainsKey("enabled") && loaded["enabled"] != null)
                    enabled = Convert.ToBoolean(loaded["enabled"]);
                if (loaded.ContainsKey("mode") && loaded["mode"] != null)
                {
                    string m = Convert.ToString(loaded["mode"]);
                    if (string.Equals(m, "always", StringComparison.OrdinalIgnoreCase))
                        mode = "always";
                }
                if (loaded.ContainsKey("prefill_shell_skill") && loaded["prefill_shell_skill"] != null)
                    prefillSkill = Convert.ToBoolean(loaded["prefill_shell_skill"]);
                else if (loaded.ContainsKey("prefillShellSkill") && loaded["prefillShellSkill"] != null)
                    prefillSkill = Convert.ToBoolean(loaded["prefillShellSkill"]);

                if (loaded.ContainsKey("mcps") && loaded["mcps"] is IEnumerable)
                {
                    foreach (object item in (IEnumerable)loaded["mcps"])
                    {
                        if (item is string)
                        {
                            string name = CleanMcpName((string)item);
                            if (!string.IsNullOrEmpty(name) && seenMcp.Add(name))
                                mcps.Add(new Dictionary<string, object> { { "name", name }, { "enabled", true } });
                        }
                        else if (item is Dictionary<string, object>)
                        {
                            var d = (Dictionary<string, object>)item;
                            string name = d.ContainsKey("name") ? CleanMcpName(Convert.ToString(d["name"])) : "";
                            bool on = !d.ContainsKey("enabled") || d["enabled"] == null || Convert.ToBoolean(d["enabled"]);
                            if (!string.IsNullOrEmpty(name) && seenMcp.Add(name))
                                mcps.Add(new Dictionary<string, object> { { "name", name }, { "enabled", on } });
                        }
                    }
                }

                string[] discKeys = new[] { "discovered_remote_mcps", "remoteMcps" };
                for (int k = 0; k < discKeys.Length; k++)
                {
                    string dk = discKeys[k];
                    if (loaded.ContainsKey(dk) && loaded[dk] is IEnumerable)
                    {
                        foreach (object item in (IEnumerable)loaded[dk])
                        {
                            string name = CleanMcpName(Convert.ToString(item));
                            if (!string.IsNullOrEmpty(name) && seenDisc.Add(name))
                                discovered.Add(name);
                        }
                    }
                }
            }

            return new Dictionary<string, object>
            {
                { "version", 1 },
                { "enabled", enabled },
                { "mode", mode },
                { "prefill_shell_skill", prefillSkill },
                { "mcps", mcps },
                { "discovered_remote_mcps", discovered }
            };
        }

        private Dictionary<string, object> LoadPreregister()
        {
            var disk = LoadPreregisterDisk();
            var localMcps = new List<string>();
            var remoteMcps = new List<string>();
            var seenRemote = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

            if (File.Exists(GetRemoteStatePath()) || File.Exists(GetRemoteConfigPath()))
            {
                string defRemote = "Gemini Shell Bridge Remote";
                if (seenRemote.Add(defRemote))
                    remoteMcps.Add(defRemote);
            }

            var discList = (List<string>)disk["discovered_remote_mcps"];
            for (int i = 0; i < discList.Count; i++)
            {
                if (seenRemote.Add(discList[i]))
                    remoteMcps.Add(discList[i]);
            }
            remoteMcps.Sort(StringComparer.OrdinalIgnoreCase);

            return new Dictionary<string, object>
            {
                { "version", 1 },
                { "enabled", disk["enabled"] },
                { "mode", disk["mode"] },
                { "prefillShellSkill", disk["prefill_shell_skill"] },
                { "prefill_shell_skill", disk["prefill_shell_skill"] },
                { "mcps", disk["mcps"] },
                { "localMcps", localMcps },
                { "remoteMcps", remoteMcps }
            };
        }

        private Dictionary<string, object> UpdatePreregisterFromRequest(Dictionary<string, object> body)
        {
            var disk = LoadPreregisterDisk();
            var mcps = (List<Dictionary<string, object>>)disk["mcps"];

            if (body != null)
            {
                if (body.ContainsKey("enabled") && body["enabled"] != null)
                    disk["enabled"] = Convert.ToBoolean(body["enabled"]);
                if (body.ContainsKey("mode") && body["mode"] != null)
                {
                    string m = Convert.ToString(body["mode"]);
                    disk["mode"] = string.Equals(m, "always", StringComparison.OrdinalIgnoreCase) ? "always" : "smart";
                }
                if (body.ContainsKey("prefillShellSkill") && body["prefillShellSkill"] != null)
                    disk["prefill_shell_skill"] = Convert.ToBoolean(body["prefillShellSkill"]);
                else if (body.ContainsKey("prefill_shell_skill") && body["prefill_shell_skill"] != null)
                    disk["prefill_shell_skill"] = Convert.ToBoolean(body["prefill_shell_skill"]);

                if (body.ContainsKey("toggleName") && body["toggleName"] != null)
                {
                    string target = CleanMcpName(Convert.ToString(body["toggleName"]));
                    bool on = !body.ContainsKey("toggleEnabled") || body["toggleEnabled"] == null || Convert.ToBoolean(body["toggleEnabled"]);
                    if (!string.IsNullOrEmpty(target))
                    {
                        bool found = false;
                        for (int i = 0; i < mcps.Count; i++)
                        {
                            if (string.Equals(Convert.ToString(mcps[i]["name"]), target, StringComparison.OrdinalIgnoreCase))
                            {
                                mcps[i]["enabled"] = on;
                                found = true;
                                break;
                            }
                        }
                        if (!found)
                            mcps.Add(new Dictionary<string, object> { { "name", target }, { "enabled", on } });
                    }
                }

                if (body.ContainsKey("addName") && body["addName"] != null)
                {
                    string target = CleanMcpName(Convert.ToString(body["addName"]));
                    if (!string.IsNullOrEmpty(target))
                    {
                        bool found = false;
                        for (int i = 0; i < mcps.Count; i++)
                        {
                            if (string.Equals(Convert.ToString(mcps[i]["name"]), target, StringComparison.OrdinalIgnoreCase))
                            {
                                mcps[i]["enabled"] = true;
                                found = true;
                                break;
                            }
                        }
                        if (!found)
                            mcps.Add(new Dictionary<string, object> { { "name", target }, { "enabled", true } });
                    }
                }

                if (body.ContainsKey("removeName") && body["removeName"] != null)
                {
                    string target = CleanMcpName(Convert.ToString(body["removeName"]));
                    if (!string.IsNullOrEmpty(target))
                    {
                        for (int i = mcps.Count - 1; i >= 0; i--)
                        {
                            if (string.Equals(Convert.ToString(mcps[i]["name"]), target, StringComparison.OrdinalIgnoreCase))
                                mcps.RemoveAt(i);
                        }
                    }
                }

                if (body.ContainsKey("mcps") && body["mcps"] is IEnumerable)
                {
                    var next = new List<Dictionary<string, object>>();
                    var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                    foreach (object item in (IEnumerable)body["mcps"])
                    {
                        if (item is string)
                        {
                            string name = CleanMcpName((string)item);
                            if (!string.IsNullOrEmpty(name) && seen.Add(name))
                                next.Add(new Dictionary<string, object> { { "name", name }, { "enabled", true } });
                        }
                        else if (item is Dictionary<string, object>)
                        {
                            var d = (Dictionary<string, object>)item;
                            string name = d.ContainsKey("name") ? CleanMcpName(Convert.ToString(d["name"])) : "";
                            bool on = !d.ContainsKey("enabled") || d["enabled"] == null || Convert.ToBoolean(d["enabled"]);
                            if (!string.IsNullOrEmpty(name) && seen.Add(name))
                                next.Add(new Dictionary<string, object> { { "name", name }, { "enabled", on } });
                        }
                    }
                    disk["mcps"] = next;
                }
            }

            SaveJsonFile(GetPreregisterPath(), disk);
            NotifyApproverPreregisterChanged();
            return new Dictionary<string, object>
            {
                { "ok", true },
                { "preregister", LoadPreregister() }
            };
        }

        private void SetDiscoveredRemoteMcps(List<string> names)
        {
            var disk = LoadPreregisterDisk();
            var prevDisc = new HashSet<string>((List<string>)disk["discovered_remote_mcps"], StringComparer.OrdinalIgnoreCase);
            var nextDisc = new List<string>();
            var nextSet = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            if (names != null)
            {
                for (int i = 0; i < names.Count; i++)
                {
                    string clean = CleanMcpName(names[i]);
                    if (!string.IsNullOrEmpty(clean) && nextSet.Add(clean))
                        nextDisc.Add(clean);
                }
            }
            nextDisc.Sort(StringComparer.OrdinalIgnoreCase);
            disk["discovered_remote_mcps"] = nextDisc;

            // Prune previously discovered remote MCPs that disappeared in the fresh scan.
            var mcps = (List<Dictionary<string, object>>)disk["mcps"];
            for (int i = mcps.Count - 1; i >= 0; i--)
            {
                string name = mcps[i].ContainsKey("name") ? CleanMcpName(Convert.ToString(mcps[i]["name"])) : "";
                if (!string.IsNullOrEmpty(name) && prevDisc.Contains(name) && !nextSet.Contains(name))
                    mcps.RemoveAt(i);
            }

            SaveJsonFile(GetPreregisterPath(), disk);
            NotifyApproverPreregisterChanged();
        }

        private void AddDiscoveredRemoteMcps(List<string> names, bool autoEnable)
        {
            if (names == null || names.Count == 0)
                return;
            var disk = LoadPreregisterDisk();
            var disc = (List<string>)disk["discovered_remote_mcps"];
            var mcps = (List<Dictionary<string, object>>)disk["mcps"];
            var seenDisc = new HashSet<string>(disc, StringComparer.OrdinalIgnoreCase);

            for (int i = 0; i < names.Count; i++)
            {
                string clean = CleanMcpName(names[i]);
                if (string.IsNullOrEmpty(clean))
                    continue;
                if (seenDisc.Add(clean))
                    disc.Add(clean);
                if (autoEnable)
                {
                    bool exists = false;
                    for (int j = 0; j < mcps.Count; j++)
                    {
                        if (string.Equals(Convert.ToString(mcps[j]["name"]), clean, StringComparison.OrdinalIgnoreCase))
                        {
                            exists = true;
                            break;
                        }
                    }
                    if (!exists)
                        mcps.Add(new Dictionary<string, object> { { "name", clean }, { "enabled", true } });
                }
            }
            disc.Sort(StringComparer.OrdinalIgnoreCase);
            SaveJsonFile(GetPreregisterPath(), disk);
            NotifyApproverPreregisterChanged();
        }

        private Dictionary<string, object> ReadRunningRemoteState()
        {
            var st = LoadJsonFile(GetRemoteStatePath());
            if (st == null || !st.ContainsKey("pid"))
                return null;
            try
            {
                int pid = Convert.ToInt32(st["pid"]);
                if (IsPidAlive(pid))
                    return st;
            }
            catch { }
            return null;
        }

        private string FindCloudflared()
        {
            string localApp = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            var candidates = new List<string>
            {
                Path.Combine(_dataDir, "bin", "cloudflared.exe"),
                Path.Combine(localApp, "gemini-shell-bridge", "bin", "cloudflared.exe"),
                Path.Combine(localApp, "Microsoft", "WinGet", "Links", "cloudflared.exe"),
                Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "cloudflared", "cloudflared.exe"),
                Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFilesX86), "cloudflared", "cloudflared.exe")
            };
            for (int i = 0; i < candidates.Count; i++)
            {
                if (File.Exists(candidates[i]))
                    return candidates[i];
            }
            return FindInPath("cloudflared.exe");
        }

        private static string FindInPath(string exeName)
        {
            string pathEnv = Environment.GetEnvironmentVariable("PATH") ?? "";
            string[] dirs = pathEnv.Split(';');
            for (int i = 0; i < dirs.Length; i++)
            {
                string d = dirs[i].Trim();
                if (string.IsNullOrEmpty(d))
                    continue;
                try
                {
                    string cand = Path.Combine(d, exeName);
                    if (File.Exists(cand))
                        return cand;
                }
                catch { }
            }
            return null;
        }

        private static string FindPythonExecutable()
        {
            string envPy = Environment.GetEnvironmentVariable("GSB_PYTHON");
            if (!string.IsNullOrEmpty(envPy) && File.Exists(envPy))
                return envPy;

            string pathEnv = Environment.GetEnvironmentVariable("PATH") ?? "";
            string[] dirs = pathEnv.Split(';');
            for (int i = 0; i < dirs.Length; i++)
            {
                string d = dirs[i].Trim();
                if (string.IsNullOrEmpty(d))
                    continue;
                try
                {
                    string cand = Path.Combine(d, "python.exe");
                    if (File.Exists(cand) && cand.IndexOf("WindowsApps", StringComparison.OrdinalIgnoreCase) < 0)
                        return cand;
                }
                catch { }
            }

            string roaming = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
            string uvDir = Path.Combine(roaming, "uv", "python");
            if (Directory.Exists(uvDir))
            {
                try
                {
                    string[] found = Directory.GetFiles(uvDir, "python.exe", SearchOption.AllDirectories);
                    if (found.Length > 0)
                        return found[0];
                }
                catch { }
            }

            string localApp = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            string pyProg = Path.Combine(localApp, "Programs", "Python");
            if (Directory.Exists(pyProg))
            {
                try
                {
                    string[] found = Directory.GetFiles(pyProg, "python.exe", SearchOption.AllDirectories);
                    if (found.Length > 0)
                        return found[0];
                }
                catch { }
            }
            return null;
        }

        private static bool IsPidAlive(int pid)
        {
            if (pid <= 1)
                return false;
            try
            {
                var p = Process.GetProcessById(pid);
                return !p.HasExited;
            }
            catch
            {
                return false;
            }
        }

        private static void KillPidQuietly(int pid)
        {
            if (pid <= 1)
                return;
            try
            {
                var p = Process.GetProcessById(pid);
                if (!p.HasExited)
                    p.Kill();
            }
            catch { }
        }

        private static string GenerateUrlSafeSecret()
        {
            byte[] bytes = new byte[32];
            using (var rng = new RNGCryptoServiceProvider())
            {
                rng.GetBytes(bytes);
            }
            return Convert.ToBase64String(bytes).Replace("+", "-").Replace("/", "_").TrimEnd('=');
        }

        private static Dictionary<string, object> LoadJsonFile(string path)
        {
            if (!File.Exists(path))
                return null;
            try
            {
                var serializer = new JavaScriptSerializer();
                return serializer.Deserialize<Dictionary<string, object>>(File.ReadAllText(path, Encoding.UTF8));
            }
            catch
            {
                return null;
            }
        }

        private static readonly Encoding Utf8NoBom = new UTF8Encoding(false);

        private static void SaveJsonFile(string path, Dictionary<string, object> data)
        {
            string dir = Path.GetDirectoryName(path);
            if (!string.IsNullOrEmpty(dir))
                Directory.CreateDirectory(dir);
            var serializer = new JavaScriptSerializer();
            string json = serializer.Serialize(data);
            string tmp = path + ".tmp";
            File.WriteAllText(tmp, json, Utf8NoBom);
            if (File.Exists(path))
                File.Delete(path);
            File.Move(tmp, path);
        }

        private static Dictionary<string, object> ReadJsonBody(HttpListenerRequest req, JavaScriptSerializer serializer)
        {
            using (var reader = new StreamReader(req.InputStream, Encoding.UTF8))
            {
                string raw = reader.ReadToEnd();
                if (string.IsNullOrEmpty(raw))
                    return new Dictionary<string, object>();
                return serializer.Deserialize<Dictionary<string, object>>(raw);
            }
        }

        private static void WriteText(HttpListenerResponse resp, int status, string content, string contentType)
        {
            byte[] buf = Encoding.UTF8.GetBytes(content);
            resp.StatusCode = status;
            resp.ContentType = contentType;
            resp.ContentLength64 = buf.Length;
            resp.OutputStream.Write(buf, 0, buf.Length);
            resp.OutputStream.Close();
        }

        private static void WriteJson(HttpListenerResponse resp, int status, string json)
        {
            WriteText(resp, status, json, "application/json; charset=utf-8");
        }

        public void Dispose()
        {
            _stopped = true;
            lock (_stateLock)
            {
                StopApproverLocked();
            }
            try { SetThreadExecutionState(ES_CONTINUOUS); } catch { }
            try
            {
                if (_trayIcon != null)
                {
                    _trayIcon.Visible = false;
                    _trayIcon.Dispose();
                    _trayIcon = null;
                }
            }
            catch { }
            try
            {
                if (_listener != null)
                {
                    _listener.Stop();
                    _listener.Close();
                    _listener = null;
                }
            }
            catch { }
        }
    }
}
