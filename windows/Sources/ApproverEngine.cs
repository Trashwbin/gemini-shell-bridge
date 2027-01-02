using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;
using System.Windows.Automation;

namespace GeminiShellBridge
{
    /// <summary>
    /// Single-instance Session-1 UIA Auto-Approver and Hook Event Bus consumer.
    /// Holds Named Mutex Local\GeminiShellBridge.Approver + approver.lock PID file,
    /// writes structured logs to logs\approver.log, and deduplicates clicks with cooldown.
    /// </summary>
    public class ApproverEngine : IDisposable
    {
        public const string MutexName = "Local\\GeminiShellBridge.Approver";
        private static readonly Encoding Utf8NoBom = new UTF8Encoding(false);

        private readonly string _dataDir;
        private readonly string _mediaRoot;
        private readonly string _logPath;
        private readonly object _logLock = new object();
        private readonly Dictionary<string, DateTime> _clickCooldown = new Dictionary<string, DateTime>(StringComparer.OrdinalIgnoreCase);

        private Mutex _mutex;
        private FileStream _lockStream;
        private volatile bool _stopRequested;
        private DateTime _lastHintUtc = DateTime.MinValue;
        private int _approvedCount;

        public ApproverEngine(string dataDir, string mediaRoot)
        {
            _dataDir = dataDir;
            _mediaRoot = mediaRoot;
            string envLog = Environment.GetEnvironmentVariable("GSB_LOG_DIR");
            string logDir = !string.IsNullOrEmpty(envLog) ? envLog : Path.Combine(_dataDir, "logs");
            _logPath = Path.Combine(logDir, "approver.log");
        }

        public int ApprovedCount { get { return _approvedCount; } }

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

        private Dictionary<string, object> LoadHooksConfig()
        {
            string path = Path.Combine(_dataDir, "hooks-config.json");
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
            }
            actions += ProcessPendingHooks(windows);
            return actions;
        }

        private int ProcessPendingHooks(List<AutomationElement> windows)
        {
            var hc = LoadHooksConfig();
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
                            ok = UiaSupport.SendPromptToWindow(windows[0], "Continue previous task (MCP re-attached). @Gemini Shell Bridge Remote @gsb", false);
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
