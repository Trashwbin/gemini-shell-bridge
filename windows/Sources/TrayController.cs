using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Net;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;
using System.Windows.Forms;

namespace GeminiShellBridge
{
    /// <summary>
    /// Native Windows system tray controller + loopback control-panel HTTP bridge.
    /// Serves windows/ui/panel.html in a native frameless Edge WebView window (--app=...)
    /// with zero NuGet / external SDK dependencies.
    /// </summary>
    public class TrayController : IDisposable
    {
        private readonly string _dataDir;
        private readonly string _mediaRoot;
        private readonly string _uiHtmlPath;
        private readonly string _token;
        private HttpListener _listener;
        private Thread _httpThread;
        private NotifyIcon _trayIcon;
        private int _port;
        private volatile bool _stopped;

        public TrayController(string dataDir, string mediaRoot, string uiHtmlPath)
        {
            _dataDir = dataDir;
            _mediaRoot = mediaRoot;
            _uiHtmlPath = uiHtmlPath;
            _token = Guid.NewGuid().ToString("N");
        }

        public void Run()
        {
            StartLocalServer();

            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);

            var menu = new ContextMenuStrip();
            menu.Items.Add("打开控制面板 (Control Panel)", null, delegate { OpenPanelWindow(); });
            menu.Items.Add("运行 Preflight 自检", null, delegate { OpenPanelWindow(); });
            menu.Items.Add(new ToolStripSeparator());
            menu.Items.Add("退出 (Exit)", null, delegate { Application.Exit(); });

            _trayIcon = new NotifyIcon();
            _trayIcon.Icon = SystemIcons.Application;
            _trayIcon.Text = "Gemini Shell Bridge (Windows)";
            _trayIcon.ContextMenuStrip = menu;
            _trayIcon.Visible = true;
            _trayIcon.DoubleClick += delegate { OpenPanelWindow(); };

            OpenPanelWindow();
            Application.Run();
        }

        private void StartLocalServer()
        {
            var rng = new Random();
            for (int attempt = 0; attempt < 20; attempt++)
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
            for (int i = 0; i < edgeCandidates.Length; i++)
            {
                if (File.Exists(edgeCandidates[i]))
                {
                    try
                    {
                        var psi = new ProcessStartInfo(edgeCandidates[i], string.Format("--app=\"{0}\" --window-size=920,680", url));
                        psi.UseShellExecute = false;
                        Process.Start(psi);
                        return;
                    }
                    catch
                    {
                    }
                }
            }
            try
            {
                Process.Start(new ProcessStartInfo(url) { UseShellExecute = true });
            }
            catch
            {
            }
        }

        private void HttpLoop()
        {
            var serializer = new JavaScriptSerializer();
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

                try
                {
                    HandleRequest(ctx, serializer);
                }
                catch (Exception ex)
                {
                    try
                    {
                        WriteJson(ctx.Response, 500, serializer.Serialize(new Dictionary<string, object>
                        {
                            { "ok", false },
                            { "error", ex.Message }
                        }));
                    }
                    catch { }
                }
            }
        }

        private void HandleRequest(HttpListenerContext ctx, JavaScriptSerializer serializer)
        {
            string path = ctx.Request.Url.AbsolutePath ?? "/";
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

            if (path == "/api/preflight")
            {
                var pre = Program.BuildPreflightReport(_dataDir);
                WriteJson(ctx.Response, 200, serializer.Serialize(pre));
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

            if (path == "/api/dispatch" && ctx.Request.HttpMethod == "POST")
            {
                using (var reader = new StreamReader(ctx.Request.InputStream, Encoding.UTF8))
                {
                    string body = reader.ReadToEnd();
                    var data = serializer.Deserialize<Dictionary<string, object>>(body);
                    string prompt = data != null && data.ContainsKey("prompt") ? Convert.ToString(data["prompt"]) : "";
                    bool newChat = data != null && data.ContainsKey("newChat") && Convert.ToBoolean(data["newChat"]);
                    var wins = UiaSupport.FindGeminiWindows();
                    bool ok = wins.Count > 0 && UiaSupport.SendPromptToWindow(wins[0], prompt, newChat);
                    WriteJson(ctx.Response, 200, serializer.Serialize(new Dictionary<string, object>
                    {
                        { "ok", ok },
                        { "windowCount", wins.Count }
                    }));
                }
                return;
            }

            WriteJson(ctx.Response, 404, "{\"ok\":false,\"error\":\"not_found\"}");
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
