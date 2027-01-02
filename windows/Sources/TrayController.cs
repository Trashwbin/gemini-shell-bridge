using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Net;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Web.Script.Serialization;
using System.Windows.Forms;

namespace GeminiShellBridge
{
    /// <summary>
    /// Native Windows system tray controller + loopback control-panel HTTP bridge.
    /// Serves windows/ui/panel.html in a compact macOS-parity Edge --app window
    /// (560x720) with real backend controls for Helper, Remote MCP, cloudflared
    /// one-click install, UIA Approver, Hooks, Sessions, and Subagents.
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
                string exeDir = AppDomain.CurrentDomain.BaseDirectory;
                string dir = exeDir;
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

        private string GetPrefsPath()
        {
            return Path.Combine(_dataDir, "win-prefs.json");
        }

        private string GetRemoteConfigPath()
        {
            return Path.Combine(_dataDir, "remote-config.json");
        }

        private string GetRemoteStatePath()
        {
            return Path.Combine(_dataDir, "remote-state.json");
        }

        private string GetPreregisterPath()
        {
            return Path.Combine(_dataDir, "mcp-preregister.json");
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

            _httpThread = new Thread(HttpLoop);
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
                            "--app=\"{0}\" --window-size=560,720 --user-data-dir=\"{1}\" --no-first-run --disable-extensions",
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
            var serializer = new JavaScriptSerializer();
            serializer.MaxJsonLength = 16 * 1024 * 1024;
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

                // Dispatch each request on a thread-pool worker so slow operations
                // (like starting remote tunnel) never block /api/status polling.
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

            if (path == "/api/preflight")
            {
                WriteJson(ctx.Response, 200, serializer.Serialize(Program.BuildPreflightReport(_dataDir)));
                return;
            }

            if (path == "/api/uia-dump")
            {
                var dumps = UiaSupport.DumpGeminiWindows(160, 12);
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

            if (path == "/api/preregister" && method == "POST")
            {
                var body = ReadJsonBody(ctx.Request, serializer);
                var data = LoadPreregister();
                if (body != null)
                {
                    if (body.ContainsKey("enabled"))
                        data["enabled"] = Convert.ToBoolean(body["enabled"]);
                    if (body.ContainsKey("servers"))
                        data["servers"] = body["servers"];
                }
                SaveJsonFile(GetPreregisterPath(), data);
                WriteJson(ctx.Response, 200, serializer.Serialize(new Dictionary<string, object>
                {
                    { "ok", true },
                    { "preregister", data }
                }));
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

            if (path == "/api/skill/content" && method == "GET")
            {
                string skillPath = Path.Combine(_repoRoot, "skill", "SKILL.md");
                if (File.Exists(skillPath))
                {
                    WriteJson(ctx.Response, 200, serializer.Serialize(new Dictionary<string, object>
                    {
                        { "ok", true },
                        { "path", skillPath },
                        { "content", File.ReadAllText(skillPath, Encoding.UTF8) }
                    }));
                }
                else
                {
                    WriteJson(ctx.Response, 404, serializer.Serialize(new Dictionary<string, object>
                    {
                        { "ok", false },
                        { "error", "SKILL.md not found" }
                    }));
                }
                return;
            }

            if (path == "/api/logs/open" && method == "POST")
            {
                var body = ReadJsonBody(ctx.Request, serializer);
                string target = (body != null && body.ContainsKey("target")) ? Convert.ToString(body["target"]) : "folder";
                bool ok = OpenLogTarget(target);
                WriteJson(ctx.Response, 200, serializer.Serialize(new Dictionary<string, object>
                {
                    { "ok", ok }
                }));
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

            string skillPath = Path.Combine(_repoRoot, "skill", "SKILL.md");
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
            snapshot["skill"] = new Dictionary<string, object>
            {
                { "exists", File.Exists(skillPath) },
                { "path", skillPath }
            };
            snapshot["cli"] = new Dictionary<string, object>
            {
                { "available", File.Exists(cliPath) && !string.IsNullOrEmpty(pyPath) },
                { "path", cliPath }
            };
            snapshot["prefs"] = prefs;
            snapshot["preregister"] = LoadPreregister();
            return snapshot;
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
                        if (pid > 0 && IsPidAlive(pid))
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
            string localApp = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            string[] candidates = new[]
            {
                Path.Combine(localApp, "Programs", "Gemini", "Gemini.exe"),
                Path.Combine(localApp, "Gemini", "Gemini.exe"),
                Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "Gemini", "Gemini.exe")
            };
            for (int i = 0; i < candidates.Length; i++)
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

            try
            {
                var psi = new ProcessStartInfo(py, string.Join(" ", argList.ToArray()));
                psi.WorkingDirectory = _repoRoot;
                psi.UseShellExecute = false;
                psi.CreateNoWindow = true;
                psi.EnvironmentVariables["GSB_REMOTE_SECRET"] = secret;
                if (mode == "fixed" && !string.IsNullOrEmpty(tunnelToken))
                    psi.EnvironmentVariables["GSB_REMOTE_TUNNEL_TOKEN"] = tunnelToken;
                Process.Start(psi);
            }
            catch (Exception ex)
            {
                return new Dictionary<string, object> { { "ok", false }, { "error", ex.Message } };
            }

            for (int i = 0; i < 45; i++)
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
                        throw new InvalidOperationException("下载的文件不完整，请重试或改用 winget 安装");

                    if (File.Exists(targetExe))
                        File.Delete(targetExe);
                    File.Move(tmpExe, targetExe);
                    _cloudflaredInstallStatus = "安装完成";
                    _cloudflaredInstallError = "";
                }
                catch (Exception ex)
                {
                    try { if (File.Exists(tmpExe)) File.Delete(tmpExe); } catch { }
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

        private Dictionary<string, object> ScanGeminiSessions()
        {
            var dumps = UiaSupport.DumpGeminiWindows(160, 10);
            var sessions = new List<Dictionary<string, object>>();
            for (int w = 0; w < dumps.Count; w++)
            {
                UiaWindowDump win = dumps[w];
                if (win == null || win.nodes == null)
                    continue;
                var seen = new HashSet<string>();
                for (int i = 0; i < win.nodes.Count; i++)
                {
                    UiaNodeInfo n = win.nodes[i];
                    string name = (n != null && n.name != null) ? n.name.Trim() : "";
                    string ct = (n != null && n.controlType != null) ? n.controlType : "";
                    if (string.IsNullOrEmpty(name) || name.Length < 2 || name.Length > 100)
                        continue;
                    if (ct.IndexOf("ListItem", StringComparison.OrdinalIgnoreCase) >= 0 ||
                        ct.IndexOf("TreeItem", StringComparison.OrdinalIgnoreCase) >= 0 ||
                        ct.IndexOf("Hyperlink", StringComparison.OrdinalIgnoreCase) >= 0)
                    {
                        if (seen.Add(name))
                        {
                            sessions.Add(new Dictionary<string, object>
                            {
                                { "title", name },
                                { "type", "history" }
                            });
                        }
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
                { "language", "system" },
                { "autoWake", true },
                { "autoReattach", true },
                { "cleanupPolicy", "30m" },
                { "autoGc", true }
            };
            var loaded = LoadJsonFile(GetPrefsPath());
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

        private Dictionary<string, object> LoadPreregister()
        {
            var loaded = LoadJsonFile(GetPreregisterPath());
            if (loaded == null)
            {
                loaded = new Dictionary<string, object>
                {
                    { "enabled", true },
                    { "servers", new List<object>() }
                };
            }
            return loaded;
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
            string pathEnv = Environment.GetEnvironmentVariable("PATH") ?? "";
            string[] dirs = pathEnv.Split(';');
            for (int i = 0; i < dirs.Length; i++)
            {
                string d = dirs[i].Trim();
                if (string.IsNullOrEmpty(d))
                    continue;
                try
                {
                    string cand = Path.Combine(d, "cloudflared.exe");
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

        private static void SaveJsonFile(string path, Dictionary<string, object> data)
        {
            string dir = Path.GetDirectoryName(path);
            if (!string.IsNullOrEmpty(dir))
                Directory.CreateDirectory(dir);
            var serializer = new JavaScriptSerializer();
            string json = serializer.Serialize(data);
            string tmp = path + ".tmp";
            File.WriteAllText(tmp, json, Encoding.UTF8);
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
