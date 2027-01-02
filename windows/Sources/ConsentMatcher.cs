using System;
using System.Collections.Generic;
using System.Windows;
using System.Windows.Automation;

namespace GeminiShellBridge
{
    public class ConsentMatch
    {
        public AutomationElement allowButton;
        public string buttonLabel;
        public string matchedHint;
        public string dedupKey;
    }

    /// <summary>
    /// Locates pending MCP tool consent buttons inside a Gemini for Windows Electron Document
    /// only when trusted server/tool context is visibly present in the same window.
    /// </summary>
    public static class ConsentMatcher
    {
        public static ConsentMatch FindPendingConsent(AutomationElement window, int maxNodes)
        {
            if (window == null)
                return null;

            AutomationElement root = UiaSupport.FindGeminiDocument(window);
            if (root == null)
                root = window;

            string matchedHint = null;
            AutomationElement candidateButton = null;
            string candidateLabel = null;
            string candidateRect = "";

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
                    string name = cur.Current.Name ?? "";
                    if (matchedHint == null && !string.IsNullOrEmpty(name) &&
                        GeminiLexicon.ContainsAny(name, GeminiLexicon.TrustedServerHints))
                    {
                        matchedHint = name.Length > 120 ? name.Substring(0, 120) : name;
                    }

                    if (candidateButton == null &&
                        cur.Current.ControlType == ControlType.Button &&
                        cur.Current.IsEnabled &&
                        !cur.Current.IsOffscreen &&
                        GeminiLexicon.EqualsAny(name, GeminiLexicon.AllowButtonLabels) &&
                        !GeminiLexicon.EqualsAny(name, GeminiLexicon.DenyButtonLabels))
                    {
                        candidateButton = cur;
                        candidateLabel = name.Trim();
                        try
                        {
                            Rect r = cur.Current.BoundingRectangle;
                            if (!r.IsEmpty && !double.IsInfinity(r.X))
                                candidateRect = string.Format("{0},{1}", (int)r.X, (int)r.Y);
                        }
                        catch { }
                    }

                    if (matchedHint != null && candidateButton != null)
                        break;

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

            if (matchedHint != null && candidateButton != null)
            {
                var m = new ConsentMatch();
                m.allowButton = candidateButton;
                m.buttonLabel = candidateLabel;
                m.matchedHint = matchedHint;
                m.dedupKey = candidateLabel + "|" + matchedHint + "|" + candidateRect;
                return m;
            }
            return null;
        }
    }
}
