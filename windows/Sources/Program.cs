using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Web.Script.Serialization;

namespace GeminiShellBridge
{
    public static class Program
    {
        public const string Version = "2.1.1-win";

        private static string GetDataDir()
        {
            string envDir = Environment.GetEnvironmentVariable("GSB_DATA_DIR");
            if (!string.IsNullOrEmpty(envDir))
                return envDir;
            string localApp = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            return Path.Combine(localApp, "gemini-shell-bridge");
        }

        private static string GetMediaRoot()
        {
            string envDir = Environment.GetEnvironmentVariable("GSB_MEDIA_TMP_ROOT");
            if (!string.IsNullOrEmpty(envDir))
                return envDir;
            return Path.Combine(Path.GetTempPath(), "gemini-shell-bridge");
        }

        public static Dictionary<string, object> BuildPreflightReport(string dataDir)
        {
            var serializer = new JavaScriptSerializer();
            string sockPath = Path.Combine(dataDir, "exec.sock");
            string remoteStatePath = Path.Combine(dataDir, "remote-state.json");
            string lockPath = Path.Combine(dataDir, "approver.lock");

            bool helperOk = File.Exists(sockPath);
            bool remoteOk = false;
            string remoteUrl = "";
            string remoteMode = "";
            if (File.Exists(remoteStatePath))
            {
                try
                {
                    var st = serializer.Deserialize<Dictionary<string, object>>(File.ReadAllText(remoteStatePath, Encoding.UTF8));
                    if (st != null)
                    {
                        remoteUrl = st.ContainsKey("mcp_url") ? Convert.ToString(st["mcp_url"]) : "";
                        remoteMode = st.ContainsKey("mode") ? Convert.ToString(st["mode"]) : "";
                        int pid = st.ContainsKey("pid") ? Convert.ToInt32(st["pid"]) : 0;
                        if (pid > 0)
                        {
                            try
                            {
                                Process.GetProcessById(pid);
                                remoteOk = !string.IsNullOrEmpty(remoteUrl);
                            }
                            catch { }
                        }
                    }
                }
                catch { }
            }

            int sessionId = UiaSupport.CurrentSessionId();
            var geminiProcs = UiaSupport.FindGeminiProcesses();
            var geminiWins = UiaSupport.FindGeminiWindows();
            bool uiaSessionOk = sessionId > 0;
            bool uiaReady = uiaSessionOk && geminiWins.Count > 0;

            var report = new Dictionary<string, object>();
            report["ok"] = true;
            report["version"] = Version;
            report["os"] = "windows";
            report["dataDir"] = dataDir;
            report["sessionId"] = sessionId;
            report["allGatesReady"] = helperOk && remoteOk && uiaReady;
            report["gates"] = new Dictionary<string, object>
            {
                {
                    "helper", new Dictionary<string, object>
                    {
                        { "ok", helperOk },
                        { "endpointFile", sockPath }
                    }
                },
                {
                    "remoteMcp", new Dictionary<string, object>
                    {
                        { "ok", remoteOk },
                        { "mode", remoteMode },
                        { "mcpUrl", remoteUrl }
                    }
                },
                {
                    "uiaEngine", new Dictionary<string, object>
                    {
                        { "ok", uiaReady },
                        { "sessionId", sessionId },
                        { "interactiveSession", uiaSessionOk },
                        { "geminiProcessCount", geminiProcs.Count },
                        { "geminiWindowCount", geminiWins.Count },
                        { "approverLockPresent", File.Exists(lockPath) }
                    }
                }
            };
            return report;
        }

        private const int ATTACH_PARENT_PROCESS = -1;

        [DllImport("kernel32.dll")]
        private static extern bool AttachConsole(int dwProcessId);

        [STAThread]
        public static int Main(string[] args)
        {
            string cmd = (args != null && args.Length > 0) ? args[0].ToLowerInvariant() : "panel";
            if (cmd != "panel")
            {
                try { AttachConsole(ATTACH_PARENT_PROCESS); } catch { }
                try { Console.OutputEncoding = Encoding.UTF8; } catch { }
            }
            string dataDir = GetDataDir();
            string mediaRoot = GetMediaRoot();
            var serializer = new JavaScriptSerializer();
            serializer.MaxJsonLength = 16 * 1024 * 1024;

            if (cmd == "version" || cmd == "--version" || cmd == "-v")
            {
                Console.WriteLine(Version);
                return 0;
            }

            if (cmd == "--help" || cmd == "-h" || cmd == "help")
            {
                Console.WriteLine("GeminiShellBridge.exe (Windows) " + Version);
                Console.WriteLine("Usage:");
                Console.WriteLine("  GeminiShellBridge.exe panel                      Launch tray icon & control panel");
                Console.WriteLine("  GeminiShellBridge.exe preflight                  Run 3-gate preflight JSON check");
                Console.WriteLine("  GeminiShellBridge.exe uia-dump [--max-nodes N]   Dump Gemini.exe UIA tree as JSON");
                Console.WriteLine("  GeminiShellBridge.exe approver [--once]          Run Session-1 UIA auto-approver");
                Console.WriteLine("  GeminiShellBridge.exe dispatch --prompt <text>   Send prompt to Gemini.exe");
                return 0;
            }

            if (cmd == "preflight")
            {
                var report = BuildPreflightReport(dataDir);
                Console.WriteLine(serializer.Serialize(report));
                return 0;
            }

            if (cmd == "uia-dump")
            {
                int maxNodes = 200;
                int maxDepth = 16;
                for (int i = 1; i < args.Length; i++)
                {
                    if (args[i] == "--max-nodes" && i + 1 < args.Length)
                    {
                        int parsed;
                        if (int.TryParse(args[i + 1], out parsed) && parsed > 0)
                            maxNodes = parsed;
                        i++;
                    }
                    else if (args[i] == "--max-depth" && i + 1 < args.Length)
                    {
                        int parsed;
                        if (int.TryParse(args[i + 1], out parsed) && parsed > 0)
                            maxDepth = parsed;
                        i++;
                    }
                }
                var dumps = UiaSupport.DumpGeminiWindows(maxNodes, maxDepth);
                var outObj = new Dictionary<string, object>();
                outObj["ok"] = true;
                outObj["sessionId"] = UiaSupport.CurrentSessionId();
                outObj["geminiProcessCount"] = UiaSupport.FindGeminiProcesses().Count;
                outObj["windowCount"] = dumps.Count;
                outObj["windows"] = dumps;
                Console.WriteLine(serializer.Serialize(outObj));
                return 0;
            }

            if (cmd == "approver")
            {
                bool once = false;
                for (int i = 1; i < args.Length; i++)
                {
                    if (args[i] == "--once")
                        once = true;
                }
                using (var engine = new ApproverEngine(dataDir, mediaRoot))
                {
                    if (!once && !engine.AcquireSingleInstance())
                    {
                        Console.Error.WriteLine("error: another GeminiShellBridge approver instance is already running");
                        return 1;
                    }
                    if (once)
                    {
                        int count = engine.RunOnce();
                        Console.WriteLine(serializer.Serialize(new Dictionary<string, object>
                        {
                            { "ok", true },
                            { "sessionId", UiaSupport.CurrentSessionId() },
                            { "actions", count }
                        }));
                        return 0;
                    }
                    Console.CancelKeyPress += delegate(object s, ConsoleCancelEventArgs e)
                    {
                        e.Cancel = true;
                        engine.RequestStop();
                    };
                    engine.RunLoop();
                }
                return 0;
            }

            if (cmd == "dispatch")
            {
                string prompt = "";
                bool newChat = false;
                for (int i = 1; i < args.Length; i++)
                {
                    if (args[i] == "--prompt" && i + 1 < args.Length)
                    {
                        prompt = args[i + 1];
                        i++;
                    }
                    else if (args[i] == "--new-chat")
                    {
                        newChat = true;
                    }
                }
                if (string.IsNullOrEmpty(prompt))
                {
                    Console.Error.WriteLine("error: --prompt is required");
                    return 2;
                }
                var wins = UiaSupport.FindGeminiWindows();
                bool ok = wins.Count > 0 && UiaSupport.SendPromptToWindow(wins[0], prompt, newChat);
                Console.WriteLine(serializer.Serialize(new Dictionary<string, object>
                {
                    { "ok", ok },
                    { "sessionId", UiaSupport.CurrentSessionId() },
                    { "windowCount", wins.Count }
                }));
                return ok ? 0 : 1;
            }

            if (cmd == "panel")
            {
                string exeDir = AppDomain.CurrentDomain.BaseDirectory;
                string uiHtml = Path.Combine(exeDir, "..", "ui", "panel.html");
                if (!File.Exists(uiHtml))
                    uiHtml = Path.Combine(exeDir, "ui", "panel.html");
                using (var tray = new TrayController(dataDir, mediaRoot, uiHtml))
                {
                    tray.Run();
                }
                return 0;
            }

            Console.Error.WriteLine("error: unknown command: " + cmd);
            return 2;
        }
    }
}
