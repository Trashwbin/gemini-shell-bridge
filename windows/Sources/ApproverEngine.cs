using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Threading;
using System.Web.Script.Serialization;
using System.Windows.Automation;

namespace GeminiShellBridge
{
    /// <summary>
    /// Single-instance Session-1 UIA Auto-Approver and Hook Event Bus consumer.
    /// Holds Named Mutex Local\GeminiShellBridge.Approver + approver.lock PID file.
    /// </summary>
    public class ApproverEngine : IDisposable
    {
        public const string MutexName = "Local\\GeminiShellBridge.Approver";

        private readonly string _dataDir;
        private readonly string _mediaRoot;
        private Mutex _mutex;
        private FileStream _lockStream;
        private volatile bool _stopRequested;
        private DateTime _lastHintUtc = DateTime.MinValue;
        private int _approvedCount;

        public ApproverEngine(string dataDir, string mediaRoot)
        {
            _dataDir = dataDir;
            _mediaRoot = mediaRoot;
        }

        public int ApprovedCount { get { return _approvedCount; } }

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
                byte[] pidBytes = System.Text.Encoding.UTF8.GetBytes(Process.GetCurrentProcess().Id.ToString() + "\n");
                _lockStream.Write(pidBytes, 0, pidBytes.Length);
                _lockStream.Flush();
            }
            catch
            {
            }
            return true;
        }

        public void RequestStop()
        {
            _stopRequested = true;
        }

        public int RunOnce()
        {
            int actions = 0;
            List<AutomationElement> windows = UiaSupport.FindGeminiWindows();
            for (int i = 0; i < windows.Count; i++)
            {
                ConsentMatch match = ConsentMatcher.FindPendingConsent(windows[i], 450);
                if (match != null && UiaSupport.TryInvoke(match.allowButton))
                {
                    _approvedCount++;
                    actions++;
                    Console.WriteLine(string.Format("[approver] clicked '{0}' (context: {1})", match.buttonLabel, match.matchedHint));
                }
            }
            actions += ProcessPendingHooks(windows);
            return actions;
        }

        private int ProcessPendingHooks(List<AutomationElement> windows)
        {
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
                    string raw = File.ReadAllText(path);
                    var doc = serializer.Deserialize<Dictionary<string, object>>(raw);
                    string reqId = doc != null && doc.ContainsKey("req_id") ? Convert.ToString(doc["req_id"]) : Path.GetFileNameWithoutExtension(path);
                    string kind = doc != null && doc.ContainsKey("kind") ? Convert.ToString(doc["kind"]) : "";
                    string message = doc != null && doc.ContainsKey("message") ? Convert.ToString(doc["message"]) : "";

                    bool ok = false;
                    string reason = "no_gemini_window";
                    if (windows.Count > 0 && kind == "wake" && !string.IsNullOrEmpty(message))
                    {
                        ok = UiaSupport.SendPromptToWindow(windows[0], message, false);
                        reason = ok ? "delivered" : "prompt_input_not_found";
                    }
                    else if (windows.Count > 0 && kind == "compaction_reattach")
                    {
                        ok = UiaSupport.FocusWindow(windows[0]);
                        reason = ok ? "focused" : "focus_failed";
                    }

                    var receipt = new Dictionary<string, object>();
                    receipt["req_id"] = reqId;
                    receipt["status"] = ok ? "ok" : "failed";
                    receipt["reason"] = reason;
                    receipt["ts"] = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
                    string resPath = Path.Combine(resultsDir, reqId + ".json");
                    File.WriteAllText(resPath, serializer.Serialize(receipt));
                    File.Delete(path);
                    handled++;
                }
                catch
                {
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
                        }
                    }
                    RunOnce();
                    Thread.Sleep(fastWake ? 250 : 900);
                }
                catch
                {
                    Thread.Sleep(1000);
                }
            }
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
