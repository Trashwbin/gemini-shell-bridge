using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Threading;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Forms;

namespace GeminiShellBridge
{
    public class UiaNodeInfo
    {
        public int index;
        public int depth;
        public string controlType;
        public string name;
        public string automationId;
        public string className;
        public bool enabled;
        public bool offscreen;
        public int[] rect;
    }

    public class UiaWindowDump
    {
        public int pid;
        public string processName;
        public string title;
        public string className;
        public int sessionId;
        public int nodeCount;
        public List<UiaNodeInfo> nodes = new List<UiaNodeInfo>();
    }

    public static class UiaSupport
    {
        [DllImport("user32.dll")]
        private static extern IntPtr GetForegroundWindow();

        [DllImport("user32.dll")]
        private static extern bool SetForegroundWindow(IntPtr hWnd);

        [DllImport("user32.dll")]
        private static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);

        [DllImport("user32.dll")]
        private static extern bool IsIconic(IntPtr hWnd);

        [DllImport("user32.dll")]
        private static extern bool SetCursorPos(int x, int y);

        [DllImport("user32.dll")]
        private static extern void mouse_event(uint dwFlags, uint dx, uint dy, uint dwData, UIntPtr dwExtraInfo);

        private const int SW_RESTORE = 9;
        private const uint MOUSEEVENTF_LEFTDOWN = 0x0002;
        private const uint MOUSEEVENTF_LEFTUP = 0x0004;

        public static bool IsWindowForeground(AutomationElement win)
        {
            if (win == null) return false;
            try
            {
                int hwndInt = win.Current.NativeWindowHandle;
                if (hwndInt == 0) return false;
                return GetForegroundWindow() == new IntPtr(hwndInt);
            }
            catch
            {
                return false;
            }
        }

        public static string GetElementText(AutomationElement el)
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

        public static string GetClipboardTextSta()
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

        public static void SetClipboardTextSta(string text)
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

        public static int CurrentSessionId()
        {
            try
            {
                return Process.GetCurrentProcess().SessionId;
            }
            catch
            {
                return -1;
            }
        }

        public static List<Process> FindGeminiProcesses()
        {
            var result = new List<Process>();
            for (int i = 0; i < GeminiLexicon.TargetProcessNames.Length; i++)
            {
                try
                {
                    Process[] procs = Process.GetProcessesByName(GeminiLexicon.TargetProcessNames[i]);
                    for (int j = 0; j < procs.Length; j++)
                    {
                        result.Add(procs[j]);
                    }
                }
                catch
                {
                }
            }
            return result;
        }

        public static List<AutomationElement> FindGeminiWindows()
        {
            var windows = new List<AutomationElement>();
            var pids = new HashSet<int>();
            List<Process> procs = FindGeminiProcesses();
            for (int i = 0; i < procs.Count; i++)
            {
                pids.Add(procs[i].Id);
            }
            if (pids.Count == 0)
                return windows;

            try
            {
                AutomationElement root = AutomationElement.RootElement;
                AutomationElementCollection children = root.FindAll(TreeScope.Children, Condition.TrueCondition);
                for (int i = 0; i < children.Count; i++)
                {
                    AutomationElement el = children[i];
                    try
                    {
                        int pid = el.Current.ProcessId;
                        if (!pids.Contains(pid))
                            continue;
                        string cls = el.Current.ClassName ?? "";
                        if (cls.IndexOf("Chrome_WidgetWin", StringComparison.OrdinalIgnoreCase) >= 0 ||
                            !string.IsNullOrEmpty(el.Current.Name))
                        {
                            windows.Add(el);
                        }
                    }
                    catch
                    {
                    }
                }
            }
            catch
            {
            }
            return windows;
        }

        public static AutomationElement FindGeminiDocument(AutomationElement win)
        {
            if (win == null)
                return null;
            try
            {
                var doc = win.FindFirst(
                    TreeScope.Descendants,
                    new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.Document));
                if (doc != null)
                    return doc;
            }
            catch { }
            return win;
        }

        public static List<UiaWindowDump> DumpGeminiWindows(int maxNodesPerWindow, int maxDepth)
        {
            var dumps = new List<UiaWindowDump>();
            List<AutomationElement> wins = FindGeminiWindows();
            for (int i = 0; i < wins.Count; i++)
            {
                AutomationElement win = wins[i];
                var dump = new UiaWindowDump();
                try
                {
                    dump.pid = win.Current.ProcessId;
                    dump.title = win.Current.Name ?? "";
                    dump.className = win.Current.ClassName ?? "";
                    try
                    {
                        Process p = Process.GetProcessById(dump.pid);
                        dump.processName = p.ProcessName;
                        dump.sessionId = p.SessionId;
                    }
                    catch
                    {
                        dump.processName = "Gemini";
                        dump.sessionId = -1;
                    }
                    AutomationElement root = FindGeminiDocument(win);
                    WalkSubtree(root, 0, maxDepth, maxNodesPerWindow, dump.nodes);
                    dump.nodeCount = dump.nodes.Count;
                    dumps.Add(dump);
                }
                catch
                {
                }
            }
            return dumps;
        }

        private static void WalkSubtree(
            AutomationElement node,
            int depth,
            int maxDepth,
            int maxNodes,
            List<UiaNodeInfo> acc)
        {
            if (node == null || depth > maxDepth || acc.Count >= maxNodes)
                return;

            try
            {
                string ct = node.Current.ControlType != null ? node.Current.ControlType.ProgrammaticName : "";
                if (ct.StartsWith("ControlType.", StringComparison.Ordinal))
                    ct = ct.Substring("ControlType.".Length);

                string name = node.Current.Name ?? "";
                string aid = node.Current.AutomationId ?? "";
                string cls = node.Current.ClassName ?? "";
                bool enabled = node.Current.IsEnabled;
                bool offscreen = node.Current.IsOffscreen;
                Rect r = node.Current.BoundingRectangle;
                int[] rectArr = (!r.IsEmpty && !double.IsInfinity(r.X) && !double.IsNaN(r.X))
                    ? new int[] { (int)r.X, (int)r.Y, (int)r.Width, (int)r.Height }
                    : new int[] { 0, 0, 0, 0 };

                if (!string.IsNullOrEmpty(name) || !string.IsNullOrEmpty(aid) || depth <= 1)
                {
                    var info = new UiaNodeInfo();
                    info.index = acc.Count;
                    info.depth = depth;
                    info.controlType = ct;
                    info.name = name;
                    info.automationId = aid;
                    info.className = cls;
                    info.enabled = enabled;
                    info.offscreen = offscreen;
                    info.rect = rectArr;
                    acc.Add(info);
                }

                if (depth == maxDepth || acc.Count >= maxNodes)
                    return;

                TreeWalker walker = TreeWalker.ControlViewWalker;
                AutomationElement child = walker.GetFirstChild(node);
                while (child != null && acc.Count < maxNodes)
                {
                    WalkSubtree(child, depth + 1, maxDepth, maxNodes, acc);
                    try
                    {
                        child = walker.GetNextSibling(child);
                    }
                    catch
                    {
                        break;
                    }
                }
            }
            catch
            {
            }
        }

        public static bool TryInvoke(AutomationElement el)
        {
            if (el == null)
                return false;
            try
            {
                object patObj;
                if (el.TryGetCurrentPattern(InvokePattern.Pattern, out patObj))
                {
                    ((InvokePattern)patObj).Invoke();
                    return true;
                }
                if (el.TryGetCurrentPattern(SelectionItemPattern.Pattern, out patObj))
                {
                    ((SelectionItemPattern)patObj).Select();
                    return true;
                }
                if (el.TryGetCurrentPattern(TogglePattern.Pattern, out patObj))
                {
                    ((TogglePattern)patObj).Toggle();
                    return true;
                }
                if (el.TryGetCurrentPattern(ExpandCollapsePattern.Pattern, out patObj))
                {
                    ((ExpandCollapsePattern)patObj).Expand();
                    return true;
                }
            }
            catch
            {
            }
            return ClickElement(el);
        }

        public static bool ClickElement(AutomationElement el)
        {
            if (el == null)
                return false;
            try
            {
                System.Windows.Point pt;
                if (el.TryGetClickablePoint(out pt))
                {
                    SetCursorPos((int)pt.X, (int)pt.Y);
                    Thread.Sleep(40);
                    mouse_event(MOUSEEVENTF_LEFTDOWN, 0, 0, 0, UIntPtr.Zero);
                    Thread.Sleep(25);
                    mouse_event(MOUSEEVENTF_LEFTUP, 0, 0, 0, UIntPtr.Zero);
                    return true;
                }
                Rect r = el.Current.BoundingRectangle;
                if (!r.IsEmpty && r.Width > 2 && r.Height > 2 && !double.IsInfinity(r.X) && !double.IsNaN(r.X))
                {
                    int cx = (int)(r.X + r.Width / 2.0);
                    int cy = (int)(r.Y + r.Height / 2.0);
                    SetCursorPos(cx, cy);
                    Thread.Sleep(40);
                    mouse_event(MOUSEEVENTF_LEFTDOWN, 0, 0, 0, UIntPtr.Zero);
                    Thread.Sleep(25);
                    mouse_event(MOUSEEVENTF_LEFTUP, 0, 0, 0, UIntPtr.Zero);
                    return true;
                }
            }
            catch
            {
            }
            return false;
        }

        public static AutomationElement FindFirstMatching(
            AutomationElement root,
            Func<AutomationElement, bool> predicate,
            int maxNodes)
        {
            if (root == null)
                return null;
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
                    if (predicate(cur))
                        return cur;
                    AutomationElement child = walker.GetFirstChild(cur);
                    while (child != null)
                    {
                        queue.Enqueue(child);
                        try
                        {
                            child = walker.GetNextSibling(child);
                        }
                        catch
                        {
                            break;
                        }
                    }
                }
                catch
                {
                }
            }
            return null;
        }

        public static bool FocusWindow(AutomationElement win)
        {
            if (win == null)
                return false;
            try
            {
                int hwndInt = win.Current.NativeWindowHandle;
                if (hwndInt != 0)
                {
                    IntPtr hwnd = new IntPtr(hwndInt);
                    if (IsIconic(hwnd))
                        ShowWindow(hwnd, SW_RESTORE);
                    SetForegroundWindow(hwnd);
                    Thread.Sleep(150);
                    return true;
                }
            }
            catch
            {
            }
            return false;
        }

        public static bool SendPromptToWindow(AutomationElement win, string prompt, bool newChat)
        {
            if (win == null || string.IsNullOrEmpty(prompt))
                return false;

            FocusWindow(win);

            if (newChat)
            {
                AutomationElement newChatBtn = FindFirstMatching(win, delegate(AutomationElement el)
                {
                    try
                    {
                        return el.Current.ControlType == ControlType.Button &&
                               GeminiLexicon.ContainsAny(el.Current.Name ?? "", GeminiLexicon.NewChatButtonHints);
                    }
                    catch { return false; }
                }, 400);
                if (newChatBtn != null)
                {
                    TryInvoke(newChatBtn);
                    Thread.Sleep(350);
                }
            }

            AutomationElement edit = FindFirstMatching(win, delegate(AutomationElement el)
            {
                try
                {
                    if (el.Current.ControlType != ControlType.Edit &&
                        el.Current.ControlType != ControlType.Document)
                        return false;
                    return GeminiLexicon.ContainsAny(el.Current.Name ?? "", GeminiLexicon.PromptInputHints);
                }
                catch { return false; }
            }, 500);

            if (edit == null)
                return false;

            try
            {
                edit.SetFocus();
                Thread.Sleep(100);
                object valObj;
                if (edit.TryGetCurrentPattern(ValuePattern.Pattern, out valObj))
                {
                    ValuePattern vp = (ValuePattern)valObj;
                    if (!vp.Current.IsReadOnly)
                    {
                        vp.SetValue(prompt);
                        Thread.Sleep(120);
                        SendKeys.SendWait("{ENTER}");
                        return true;
                    }
                }
            }
            catch
            {
            }

            try
            {
                Clipboard.SetText(prompt);
                edit.SetFocus();
                Thread.Sleep(100);
                SendKeys.SendWait("^v");
                Thread.Sleep(150);
                SendKeys.SendWait("{ENTER}");
                return true;
            }
            catch
            {
                return false;
            }
        }
    }
}
