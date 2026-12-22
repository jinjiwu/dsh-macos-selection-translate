using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Globalization;
using System.IO;
using System.Media;
using System.Net;
using System.Runtime.InteropServices;
using System.Speech.Synthesis;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Windows.Forms;

namespace DshSelectionTranslate
{
    internal static class Program
    {
        internal static Control UiAnchor;

        [STAThread]
        private static int Main()
        {
            bool createdNew;
            using (Mutex mutex = new Mutex(true, @"Local\DSHSelectionTranslateHelper", out createdNew))
            {
                if (!createdNew) return 0;

                Application.EnableVisualStyles();
                Application.SetCompatibleTextRenderingDefault(false);
                Application.ThreadException += delegate(object sender, ThreadExceptionEventArgs e)
                {
                    Log.Write("ui exception: " + e.Exception);
                };

                // A never-shown form gives background threads a UI handle to post to.
                Form anchor = new Form();
                anchor.FormBorderStyle = FormBorderStyle.None;
                anchor.ShowInTaskbar = false;
                anchor.StartPosition = FormStartPosition.Manual;
                anchor.Location = new Point(-32000, -32000);
                anchor.Size = new Size(1, 1);
                UiAnchor = anchor;
                IntPtr unused = anchor.Handle;

                TranslateApp app = new TranslateApp();
                try
                {
                    app.Start();
                    Application.Run();
                }
                catch (Exception error)
                {
                    Log.Write("fatal: " + error);
                }
                finally
                {
                    app.Shutdown();
                    try { anchor.Dispose(); } catch { }
                }
                GC.KeepAlive(mutex);
            }
            return 0;
        }

        internal static void Post(Action action)
        {
            if (action == null) return;
            try
            {
                Control anchor = UiAnchor;
                if (anchor != null && anchor.IsHandleCreated)
                {
                    if (anchor.InvokeRequired) anchor.BeginInvoke(action);
                    else action();
                }
                else
                {
                    action();
                }
            }
            catch
            {
                // The UI is already gone.
            }
        }
    }

    internal static class AppPaths
    {
        public static readonly string LocalDir = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "DSH", "SelectionTranslate");

        public static readonly string DshHome = ResolveDshHome();

        public static readonly string BridgeFile = Path.Combine(DshHome, "selection-translate", "bridge.json");
        public static readonly string LogFile = Path.Combine(LocalDir, "helper.log");

        private static string ResolveDshHome()
        {
            string fromEnvironment = Environment.GetEnvironmentVariable("DSH_HOME");
            if (!string.IsNullOrEmpty(fromEnvironment)) return fromEnvironment;
            return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".dsh");
        }
    }

    internal static class Log
    {
        private static readonly object Gate = new object();

        public static void Write(string message)
        {
            try
            {
                lock (Gate)
                {
                    Directory.CreateDirectory(AppPaths.LocalDir);
                    File.AppendAllText(
                        AppPaths.LogFile,
                        "[" + DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + "] " + message + Environment.NewLine,
                        Encoding.UTF8);
                }
            }
            catch
            {
                // diagnostics must never break the helper
            }
        }
    }

    internal static class Preferences
    {
        private static readonly string FilePath = Path.Combine(AppPaths.LocalDir, "prefs.txt");

        public static bool Automatic = false;
        public static string TargetLanguage = "auto";
        public static string SpeechEngine = "deepseek";

        public static void Load()
        {
            try
            {
                if (!File.Exists(FilePath)) return;
                foreach (string line in File.ReadAllLines(FilePath))
                {
                    int equals = line.IndexOf('=');
                    if (equals <= 0) continue;
                    string key = line.Substring(0, equals).Trim();
                    string value = line.Substring(equals + 1).Trim();
                    if (key == "mode") Automatic = value == "automatic";
                    else if (key == "targetLanguage" && value.Length > 0) TargetLanguage = value;
                    else if (key == "speechEngine" && (value == "deepseek" || value == "system")) SpeechEngine = value;
                }
            }
            catch (Exception error)
            {
                Log.Write("prefs load: " + error.Message);
            }
        }

        public static void Save()
        {
            try
            {
                Directory.CreateDirectory(AppPaths.LocalDir);
                File.WriteAllLines(FilePath, new string[]
                {
                    "mode=" + (Automatic ? "automatic" : "click"),
                    "targetLanguage=" + TargetLanguage,
                    "speechEngine=" + SpeechEngine,
                });
            }
            catch (Exception error)
            {
                Log.Write("prefs save: " + error.Message);
            }
        }
    }

    internal static class Json
    {
        public static string Quote(string value)
        {
            if (value == null) value = "";
            StringBuilder builder = new StringBuilder(value.Length + 2);
            builder.Append('"');
            foreach (char c in value)
            {
                switch (c)
                {
                    case '"': builder.Append("\\\""); break;
                    case '\\': builder.Append("\\\\"); break;
                    case '\b': builder.Append("\\b"); break;
                    case '\f': builder.Append("\\f"); break;
                    case '\n': builder.Append("\\n"); break;
                    case '\r': builder.Append("\\r"); break;
                    case '\t': builder.Append("\\t"); break;
                    default:
                        if (c < ' ') builder.Append("\\u" + ((int)c).ToString("x4"));
                        else builder.Append(c);
                        break;
                }
            }
            builder.Append('"');
            return builder.ToString();
        }

        public static string GetString(string json, string key)
        {
            if (string.IsNullOrEmpty(json)) return null;
            int index = json.IndexOf("\"" + key + "\"", StringComparison.Ordinal);
            if (index < 0) return null;
            index += key.Length + 2;
            while (index < json.Length && (char.IsWhiteSpace(json[index]) || json[index] == ':')) index++;
            if (index >= json.Length || json[index] != '"') return null;
            index++;

            StringBuilder builder = new StringBuilder();
            while (index < json.Length)
            {
                char c = json[index++];
                if (c == '"') return builder.ToString();
                if (c == '\\')
                {
                    if (index >= json.Length) break;
                    char escaped = json[index++];
                    switch (escaped)
                    {
                        case '"': builder.Append('"'); break;
                        case '\\': builder.Append('\\'); break;
                        case '/': builder.Append('/'); break;
                        case 'b': builder.Append('\b'); break;
                        case 'f': builder.Append('\f'); break;
                        case 'n': builder.Append('\n'); break;
                        case 'r': builder.Append('\r'); break;
                        case 't': builder.Append('\t'); break;
                        case 'u':
                            if (index + 4 <= json.Length)
                            {
                                int code;
                                if (int.TryParse(
                                    json.Substring(index, 4),
                                    NumberStyles.HexNumber,
                                    CultureInfo.InvariantCulture,
                                    out code))
                                {
                                    builder.Append((char)code);
                                }
                                index += 4;
                            }
                            break;
                        default: builder.Append(escaped); break;
                    }
                }
                else
                {
                    builder.Append(c);
                }
            }
            return builder.ToString();
        }
    }

    internal static class Native
    {
        public const int WH_MOUSE_LL = 14;
        public const int WM_LBUTTONDOWN = 0x0201;
        public const int WM_LBUTTONUP = 0x0202;
        public const uint KEYEVENTF_KEYUP = 0x0002;
        public const byte VK_CONTROL = 0x11;
        public const byte VK_C = 0x43;

        [StructLayout(LayoutKind.Sequential)]
        public struct POINT
        {
            public int X;
            public int Y;
        }

        [StructLayout(LayoutKind.Sequential)]
        public struct MSLLHOOKSTRUCT
        {
            public POINT pt;
            public uint mouseData;
            public uint flags;
            public uint time;
            public IntPtr dwExtraInfo;
        }

        public delegate IntPtr LowLevelMouseProc(int nCode, IntPtr wParam, IntPtr lParam);

        [DllImport("user32.dll", SetLastError = true)]
        public static extern IntPtr SetWindowsHookEx(int idHook, LowLevelMouseProc lpfn, IntPtr hMod, uint dwThreadId);

        [DllImport("user32.dll", SetLastError = true)]
        public static extern bool UnhookWindowsHookEx(IntPtr hhk);

        [DllImport("user32.dll")]
        public static extern IntPtr CallNextHookEx(IntPtr hhk, int nCode, IntPtr wParam, IntPtr lParam);

        [DllImport("kernel32.dll")]
        public static extern IntPtr GetModuleHandle(string lpModuleName);

        [DllImport("user32.dll")]
        public static extern void keybd_event(byte bVk, byte bScan, uint dwFlags, UIntPtr dwExtraInfo);

        [DllImport("user32.dll")]
        public static extern uint GetClipboardSequenceNumber();

        [DllImport("user32.dll")]
        public static extern IntPtr WindowFromPoint(POINT point);

        [DllImport("user32.dll")]
        public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint processId);

        [DllImport("user32.dll")]
        public static extern IntPtr GetForegroundWindow();

        public static bool PointIsOurs(int x, int y)
        {
            try
            {
                POINT point;
                point.X = x;
                point.Y = y;
                IntPtr window = WindowFromPoint(point);
                if (window == IntPtr.Zero) return false;
                uint pid;
                GetWindowThreadProcessId(window, out pid);
                return pid == (uint)Process.GetCurrentProcess().Id;
            }
            catch
            {
                return false;
            }
        }
    }

    internal sealed class BridgeConfig
    {
        public int Port;
        public string Token;
    }

    internal sealed class TranslationReply
    {
        public string Translation;
        public string TargetLanguage;
        public string Model;
        public string Engine;
    }

    internal static class Bridge
    {
        private static BridgeConfig ReadConfig()
        {
            try
            {
                string raw = File.ReadAllText(AppPaths.BridgeFile, Encoding.UTF8);
                Match portMatch = Regex.Match(raw, "\"port\"\\s*:\\s*(\\d+)");
                Match tokenMatch = Regex.Match(raw, "\"token\"\\s*:\\s*\"([^\"]+)\"");
                int port;
                if (!portMatch.Success || !int.TryParse(portMatch.Groups[1].Value, out port) || port <= 0 ||
                    !tokenMatch.Success)
                {
                    throw new Exception("桥接配置无效");
                }
                BridgeConfig config = new BridgeConfig();
                config.Port = port;
                config.Token = tokenMatch.Groups[1].Value;
                return config;
            }
            catch (FileNotFoundException)
            {
                throw new Exception("DSH 没有在运行，或划词翻译插件尚未启用。");
            }
            catch (DirectoryNotFoundException)
            {
                throw new Exception("DSH 没有在运行，或划词翻译插件尚未启用。");
            }
            catch (Exception error)
            {
                throw new Exception("读不到 DSH 划词翻译的桥接配置：" + error.Message);
            }
        }

        public static void Translate(string text, string target, Action<TranslationReply, string> callback)
        {
            ThreadPool.QueueUserWorkItem(delegate
            {
                try
                {
                    TranslationReply reply = TranslateNow(text, target);
                    Program.Post(delegate { callback(reply, null); });
                }
                catch (Exception error)
                {
                    string message = error.Message;
                    Program.Post(delegate { callback(null, message); });
                }
            });
        }

        private static TranslationReply TranslateNow(string text, string target)
        {
            BridgeConfig config = ReadConfig();
            string body = "{\"text\":" + Json.Quote(text) +
                          ",\"targetLanguage\":" + Json.Quote(target) + "}";
            HttpWebResponse response;
            try
            {
                response = Open(config, "/translate", body, 90000);
            }
            catch (WebException error)
            {
                throw new Exception(Describe(error));
            }

            using (response)
            using (StreamReader reader = new StreamReader(response.GetResponseStream(), Encoding.UTF8))
            {
                string json = reader.ReadToEnd();
                string translation = Json.GetString(json, "translation");
                if (translation == null) throw new Exception("DSH 返回了无法解析的结果。");
                TranslationReply reply = new TranslationReply();
                reply.Translation = translation;
                reply.TargetLanguage = Json.GetString(json, "targetLanguage");
                reply.Model = Json.GetString(json, "model");
                reply.Engine = Json.GetString(json, "engine");
                return reply;
            }
        }

        public static void Speak(string text, Action<byte[], string> callback)
        {
            ThreadPool.QueueUserWorkItem(delegate
            {
                try
                {
                    byte[] audio = SpeakNow(text);
                    Program.Post(delegate { callback(audio, null); });
                }
                catch (Exception error)
                {
                    string message = error.Message;
                    Program.Post(delegate { callback(null, message); });
                }
            });
        }

        private static byte[] SpeakNow(string text)
        {
            BridgeConfig config = ReadConfig();
            string body = "{\"text\":" + Json.Quote(text) + "}";
            HttpWebResponse response;
            try
            {
                response = Open(config, "/speak", body, 300000);
            }
            catch (WebException error)
            {
                throw new Exception(Describe(error));
            }

            using (response)
            using (Stream stream = response.GetResponseStream())
            using (MemoryStream buffer = new MemoryStream())
            {
                stream.CopyTo(buffer);
                byte[] audio = buffer.ToArray();
                if (audio.Length <= 44) throw new Exception("DSH 没有返回语音音频。");
                return audio;
            }
        }

        private static HttpWebResponse Open(BridgeConfig config, string path, string json, int timeoutMs)
        {
            HttpWebRequest request = (HttpWebRequest)WebRequest.Create(
                "http://127.0.0.1:" + config.Port + path);
            request.Method = "POST";
            request.ContentType = "application/json; charset=utf-8";
            request.Accept = "application/json";
            request.Timeout = timeoutMs;
            request.ReadWriteTimeout = timeoutMs;
            request.Headers["x-dsh-selection-token"] = config.Token;
            byte[] payload = Encoding.UTF8.GetBytes(json);
            request.ContentLength = payload.Length;
            using (Stream stream = request.GetRequestStream())
            {
                stream.Write(payload, 0, payload.Length);
            }
            return (HttpWebResponse)request.GetResponse();
        }

        private static string Describe(WebException error)
        {
            try
            {
                if (error.Response != null)
                {
                    using (HttpWebResponse response = (HttpWebResponse)error.Response)
                    using (StreamReader reader = new StreamReader(response.GetResponseStream(), Encoding.UTF8))
                    {
                        string body = reader.ReadToEnd();
                        string message = Json.GetString(body, "error");
                        if (!string.IsNullOrEmpty(message)) return message;
                        string trimmed = body.Trim();
                        if (trimmed.Length > 0) return trimmed;
                        return "请求失败（HTTP " + (int)response.StatusCode + "）。";
                    }
                }
            }
            catch
            {
                // fall through to the transport message
            }
            return "连不上 DSH：" + error.Message;
        }
    }

    internal static class SelectionCapture
    {
        public static string CaptureCopy()
        {
            uint before = Native.GetClipboardSequenceNumber();
            bool hadText = false;
            string previous = null;
            try
            {
                if (Clipboard.ContainsText())
                {
                    hadText = true;
                    previous = Clipboard.GetText();
                }
            }
            catch
            {
                // the clipboard may be held by another process
            }

            Native.keybd_event(Native.VK_CONTROL, 0, 0, UIntPtr.Zero);
            Native.keybd_event(Native.VK_C, 0, 0, UIntPtr.Zero);
            Native.keybd_event(Native.VK_C, 0, Native.KEYEVENTF_KEYUP, UIntPtr.Zero);
            Native.keybd_event(Native.VK_CONTROL, 0, Native.KEYEVENTF_KEYUP, UIntPtr.Zero);

            bool changed = false;
            string copied = null;
            DateTime deadline = DateTime.UtcNow.AddMilliseconds(850);
            while (DateTime.UtcNow < deadline)
            {
                if (Native.GetClipboardSequenceNumber() != before)
                {
                    changed = true;
                    try
                    {
                        if (Clipboard.ContainsText()) copied = Clipboard.GetText();
                    }
                    catch
                    {
                        // read again on the next loop is useless; the clipboard is busy
                    }
                    break;
                }
                Thread.Sleep(20);
            }

            if (changed && hadText && previous != null)
            {
                try { Clipboard.SetText(previous); }
                catch { }
            }
            return copied;
        }
    }

    internal static class AppIcon
    {
        private static Icon cached;

        public static Icon Get()
        {
            if (cached != null) return cached;
            try
            {
                using (Bitmap bitmap = new Bitmap(32, 32))
                {
                    using (Graphics graphics = Graphics.FromImage(bitmap))
                    {
                        graphics.SmoothingMode = SmoothingMode.AntiAlias;
                        using (SolidBrush brush = new SolidBrush(Color.FromArgb(22, 119, 255)))
                        {
                            graphics.FillEllipse(brush, 1, 1, 30, 30);
                        }
                        using (Font font = new Font("Microsoft YaHei UI", 18F, FontStyle.Bold, GraphicsUnit.Pixel))
                        using (StringFormat format = new StringFormat())
                        {
                            format.Alignment = StringAlignment.Center;
                            format.LineAlignment = StringAlignment.Center;
                            graphics.DrawString("译", font, Brushes.White, new RectangleF(0, 0, 32, 32), format);
                        }
                    }
                    IntPtr handle = bitmap.GetHicon();
                    cached = Icon.FromHandle(handle);
                }
                return cached;
            }
            catch
            {
                return SystemIcons.Application;
            }
        }
    }

    internal sealed class FloatingButtonForm : Form
    {
        public event EventHandler Clicked;
        private bool hover;

        public FloatingButtonForm()
        {
            FormBorderStyle = FormBorderStyle.None;
            ShowInTaskbar = false;
            TopMost = true;
            StartPosition = FormStartPosition.Manual;
            Size = new Size(36, 36);
            BackColor = Color.FromArgb(22, 119, 255);
            Cursor = Cursors.Hand;
            DoubleBuffered = true;
            SetStyle(
                ControlStyles.AllPaintingInWmPaint |
                ControlStyles.UserPaint |
                ControlStyles.OptimizedDoubleBuffer |
                ControlStyles.SupportsTransparentBackColor,
                true);
            Region = RoundedRegion(ClientRectangle, 11);
            MouseEnter += delegate { hover = true; Invalidate(); };
            MouseLeave += delegate { hover = false; Invalidate(); };
            MouseUp += delegate(object sender, MouseEventArgs e)
            {
                if (e.Button != MouseButtons.Left || !ClientRectangle.Contains(e.Location)) return;
                EventHandler handler = Clicked;
                if (handler != null) handler(this, EventArgs.Empty);
            };
        }

        protected override bool ShowWithoutActivation
        {
            get { return true; }
        }

        protected override CreateParams CreateParams
        {
            get
            {
                CreateParams parameters = base.CreateParams;
                parameters.ExStyle |= 0x08000000; // WS_EX_NOACTIVATE
                parameters.ExStyle |= 0x00000080; // WS_EX_TOOLWINDOW
                return parameters;
            }
        }

        protected override void OnResize(EventArgs e)
        {
            base.OnResize(e);
            if (Width <= 0 || Height <= 0) return;
            Region old = Region;
            Region = RoundedRegion(ClientRectangle, 11);
            if (old != null) old.Dispose();
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            base.OnPaint(e);
            e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
            using (SolidBrush brush = new SolidBrush(hover ? Color.FromArgb(21, 101, 220) : Color.FromArgb(22, 119, 255)))
            {
                e.Graphics.FillRectangle(brush, ClientRectangle);
            }
            using (Font font = new Font("Microsoft YaHei UI", 20F, FontStyle.Bold, GraphicsUnit.Pixel))
            using (StringFormat format = new StringFormat())
            {
                format.Alignment = StringAlignment.Center;
                format.LineAlignment = StringAlignment.Center;
                e.Graphics.DrawString("译", font, Brushes.White, new RectangleF(0, 0, Width, Height), format);
            }
        }

        public void ShowNear(Point anchor)
        {
            Rectangle area = Screen.FromPoint(anchor).WorkingArea;
            int x = anchor.X + 16;
            int y = anchor.Y + 16;
            if (x + Width > area.Right - 6) x = anchor.X - Width - 8;
            if (y + Height > area.Bottom - 6) y = anchor.Y - Height - 8;
            x = Math.Max(area.Left + 6, Math.Min(x, area.Right - Width - 6));
            y = Math.Max(area.Top + 6, Math.Min(y, area.Bottom - Height - 6));
            Location = new Point(x, y);
            Show();
            TopMost = true;
            BringToFront();
        }

        private static Region RoundedRegion(Rectangle bounds, int radius)
        {
            using (GraphicsPath path = new GraphicsPath())
            {
                int diameter = radius * 2;
                path.AddArc(bounds.X, bounds.Y, diameter, diameter, 180, 90);
                path.AddArc(bounds.Right - diameter, bounds.Y, diameter, diameter, 270, 90);
                path.AddArc(bounds.Right - diameter, bounds.Bottom - diameter, diameter, diameter, 0, 90);
                path.AddArc(bounds.X, bounds.Bottom - diameter, diameter, diameter, 90, 90);
                path.CloseFigure();
                return new Region(path);
            }
        }
    }

    internal sealed class TranslationForm : Form
    {
        private sealed class Choice
        {
            public readonly string Text;
            public readonly string Value;

            public Choice(string text, string value)
            {
                Text = text;
                Value = value;
            }

            public override string ToString()
            {
                return Text;
            }
        }

        private readonly TextBox resultBox = new TextBox();
        private readonly Label statusLabel = new Label();
        private readonly ComboBox modeCombo = new ComboBox();
        private readonly ComboBox languageCombo = new ComboBox();
        private readonly ComboBox engineCombo = new ComboBox();
        private readonly Button copyButton = new Button();
        private readonly Button speakButton = new Button();

        private string currentSource = "";
        private string lastTranslationLanguage;
        private int translationId;
        private int speechId;
        private bool speechActive;
        private bool loading = true;
        private string statusBeforeSpeech;
        private SoundPlayer player;
        private SpeechSynthesizer synthesizer;

        public bool AllowClose;

        public TranslationForm()
        {
            Text = "DSH 翻译";
            StartPosition = FormStartPosition.Manual;
            TopMost = true;
            ShowInTaskbar = false;
            MinimizeBox = false;
            MaximizeBox = false;
            KeyPreview = true;
            Font = new Font("Microsoft YaHei UI", 9F);
            ClientSize = new Size(520, 320);
            MinimumSize = new Size(420, 280);
            try { Icon = AppIcon.Get(); } catch { }

            modeCombo.DropDownStyle = ComboBoxStyle.DropDownList;
            modeCombo.Items.Add("划词即译");
            modeCombo.Items.Add("点击图标");
            modeCombo.Location = new Point(12, 10);
            modeCombo.Size = new Size(122, 26);

            languageCombo.DropDownStyle = ComboBoxStyle.DropDownList;
            languageCombo.Items.Add(new Choice("自动", "auto"));
            languageCombo.Items.Add(new Choice("简体中文", "zh-Hans"));
            languageCombo.Items.Add(new Choice("English", "en"));
            languageCombo.Items.Add(new Choice("日本語", "ja"));
            languageCombo.Items.Add(new Choice("한국어", "ko"));
            languageCombo.Location = new Point(ClientSize.Width - 12 - 112, 10);
            languageCombo.Size = new Size(112, 26);

            copyButton.Text = "复制";
            copyButton.Location = new Point(languageCombo.Left - 8 - 62, 10);
            copyButton.Size = new Size(62, 26);

            Label engineLabel = new Label();
            engineLabel.Text = "朗读语音";
            engineLabel.AutoSize = false;
            engineLabel.Location = new Point(12, 46);
            engineLabel.Size = new Size(62, 24);
            engineLabel.TextAlign = ContentAlignment.MiddleLeft;

            engineCombo.DropDownStyle = ComboBoxStyle.DropDownList;
            engineCombo.Items.Add(new Choice("DeepSeek 语音", "deepseek"));
            engineCombo.Items.Add(new Choice("系统语音", "system"));
            engineCombo.Location = new Point(78, 44);
            engineCombo.Size = new Size(150, 26);

            speakButton.Text = "朗读";
            speakButton.Location = new Point(ClientSize.Width - 12 - 78, 43);
            speakButton.Size = new Size(78, 28);

            resultBox.Multiline = true;
            resultBox.ReadOnly = true;
            resultBox.WordWrap = true;
            resultBox.ScrollBars = ScrollBars.Vertical;
            resultBox.BackColor = SystemColors.Window;
            resultBox.HideSelection = false;
            resultBox.Location = new Point(12, 82);
            resultBox.Size = new Size(ClientSize.Width - 24, ClientSize.Height - 82 - 34);
            resultBox.Font = new Font("Microsoft YaHei UI", 10.5F);

            statusLabel.Text = "";
            statusLabel.AutoSize = false;
            statusLabel.AutoEllipsis = true;
            statusLabel.TextAlign = ContentAlignment.MiddleLeft;
            statusLabel.Location = new Point(12, ClientSize.Height - 26);
            statusLabel.Size = new Size(ClientSize.Width - 24, 18);
            statusLabel.ForeColor = SystemColors.GrayText;

            Controls.Add(modeCombo);
            Controls.Add(languageCombo);
            Controls.Add(copyButton);
            Controls.Add(engineLabel);
            Controls.Add(engineCombo);
            Controls.Add(speakButton);
            Controls.Add(resultBox);
            Controls.Add(statusLabel);

            modeCombo.Anchor = AnchorStyles.Top | AnchorStyles.Left;
            languageCombo.Anchor = AnchorStyles.Top | AnchorStyles.Right;
            copyButton.Anchor = AnchorStyles.Top | AnchorStyles.Right;
            engineLabel.Anchor = AnchorStyles.Top | AnchorStyles.Left;
            engineCombo.Anchor = AnchorStyles.Top | AnchorStyles.Left;
            speakButton.Anchor = AnchorStyles.Top | AnchorStyles.Right;
            resultBox.Anchor = AnchorStyles.Top | AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right;
            statusLabel.Anchor = AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right;

            SyncFromPreferences();
            loading = false;

            modeCombo.SelectedIndexChanged += delegate
            {
                if (loading) return;
                Preferences.Automatic = modeCombo.SelectedIndex == 0;
                Preferences.Save();
            };
            languageCombo.SelectedIndexChanged += delegate
            {
                if (loading) return;
                Choice choice = languageCombo.SelectedItem as Choice;
                if (choice == null) return;
                Preferences.TargetLanguage = choice.Value;
                Preferences.Save();
                if (currentSource.Length > 0) StartTranslation(currentSource);
            };
            engineCombo.SelectedIndexChanged += delegate
            {
                if (loading) return;
                Choice choice = engineCombo.SelectedItem as Choice;
                if (choice == null) return;
                Preferences.SpeechEngine = choice.Value;
                Preferences.Save();
                if (speechActive) StopSpeech();
            };
            copyButton.Click += delegate { CopyTranslation(); };
            speakButton.Click += delegate { ToggleSpeech(); };
            FormClosing += OnFormClosing;
            KeyDown += delegate(object sender, KeyEventArgs e)
            {
                if (e.KeyCode == Keys.Escape)
                {
                    StopSpeech();
                    Hide();
                }
            };
        }

        public void SyncFromPreferences()
        {
            bool wasLoading = loading;
            loading = true;
            modeCombo.SelectedIndex = Preferences.Automatic ? 0 : 1;
            SelectChoice(languageCombo, Preferences.TargetLanguage, 0);
            SelectChoice(engineCombo, Preferences.SpeechEngine, 0);
            loading = wasLoading;
        }

        public void SetAutomaticFromMenu(bool automatic)
        {
            bool wasLoading = loading;
            loading = true;
            modeCombo.SelectedIndex = automatic ? 0 : 1;
            loading = wasLoading;
        }

        private static void SelectChoice(ComboBox combo, string value, int fallback)
        {
            for (int index = 0; index < combo.Items.Count; index++)
            {
                Choice choice = combo.Items[index] as Choice;
                if (choice != null && choice.Value == value)
                {
                    combo.SelectedIndex = index;
                    return;
                }
            }
            if (combo.SelectedIndex < 0) combo.SelectedIndex = fallback;
        }

        private string SelectedLanguage()
        {
            Choice choice = languageCombo.SelectedItem as Choice;
            return choice == null ? "auto" : choice.Value;
        }

        private string SelectedEngine()
        {
            Choice choice = engineCombo.SelectedItem as Choice;
            return choice == null ? "deepseek" : choice.Value;
        }

        public void Present(string text, Point anchor)
        {
            StopSpeech();
            SyncFromPreferences();
            currentSource = text ?? "";
            lastTranslationLanguage = null;
            resultBox.Text = "";
            StartTranslation(currentSource);
            PositionNear(anchor);
            Show();
            Activate();
            BringToFront();
        }

        private void PositionNear(Point anchor)
        {
            Rectangle area = Screen.FromPoint(anchor).WorkingArea;
            int x = anchor.X;
            int y = anchor.Y + 18;
            if (y + Height > area.Bottom - 8) y = anchor.Y - Height - 18;
            x = Math.Max(area.Left + 8, Math.Min(x, area.Right - Width - 8));
            y = Math.Max(area.Top + 8, Math.Min(y, area.Bottom - Height - 8));
            Location = new Point(x, y);
        }

        private void StartTranslation(string text)
        {
            StopSpeech();
            translationId++;
            int id = translationId;
            lastTranslationLanguage = null;
            resultBox.Text = "";
            statusLabel.Text = "正在翻译…";
            string target = SelectedLanguage();
            Bridge.Translate(text, target, delegate(TranslationReply reply, string error)
            {
                Program.Post(delegate
                {
                    if (id != translationId) return;
                    if (error != null)
                    {
                        resultBox.Text = "";
                        statusLabel.Text = error;
                        Log.Write("translation failed: " + error);
                        return;
                    }
                    string translation = reply.Translation ?? "";
                    resultBox.Text = translation;
                    lastTranslationLanguage = reply.TargetLanguage ?? target;
                    string engine = string.IsNullOrEmpty(reply.Engine) ? "deepseek" : reply.Engine;
                    string model = string.IsNullOrEmpty(reply.Model) ? "" : " · " + reply.Model;
                    string direction = string.IsNullOrEmpty(reply.TargetLanguage) ? "" : " → " + reply.TargetLanguage;
                    statusLabel.Text = engine + model + direction;
                });
            });
        }

        private void CopyTranslation()
        {
            if (resultBox.TextLength == 0) return;
            try
            {
                Clipboard.SetText(resultBox.Text);
                statusLabel.Text = "译文已复制到剪贴板";
            }
            catch (Exception error)
            {
                statusLabel.Text = "复制失败：" + error.Message;
            }
        }

        private string ReadingText()
        {
            if (resultBox.SelectionLength > 0)
            {
                string selected = resultBox.SelectedText;
                if (!string.IsNullOrEmpty(selected) && selected.Trim().Length > 0) return selected;
            }
            string translation = resultBox.Text;
            if (lastTranslationLanguage == "en" && !string.IsNullOrEmpty(translation) &&
                translation.Trim().Length > 0)
            {
                return translation;
            }
            if (LooksEnglish(currentSource)) return currentSource;
            if (!string.IsNullOrEmpty(translation) && translation.Trim().Length > 0) return translation;
            return null;
        }

        private static bool LooksEnglish(string text)
        {
            if (string.IsNullOrEmpty(text)) return false;
            int latin = 0;
            foreach (char c in text)
            {
                int code = (int)c;
                if ((code >= 0x3040 && code <= 0x30FF) ||
                    (code >= 0x3400 && code <= 0x4DBF) ||
                    (code >= 0x4E00 && code <= 0x9FFF) ||
                    (code >= 0xAC00 && code <= 0xD7AF))
                {
                    return false;
                }
                if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')) latin++;
            }
            return latin >= 2;
        }

        private static string SpeechLanguageFor(string text)
        {
            bool kana = false;
            bool hangul = false;
            bool han = false;
            bool cyrillic = false;
            foreach (char c in text)
            {
                int code = (int)c;
                if (code >= 0x3040 && code <= 0x30FF) kana = true;
                else if (code >= 0xAC00 && code <= 0xD7AF) hangul = true;
                else if ((code >= 0x3400 && code <= 0x4DBF) || (code >= 0x4E00 && code <= 0x9FFF)) han = true;
                else if (code >= 0x0400 && code <= 0x04FF) cyrillic = true;
            }
            if (kana) return "ja-JP";
            if (hangul) return "ko-KR";
            if (han) return "zh-CN";
            if (cyrillic) return "ru-RU";
            return "en-US";
        }

        private void ToggleSpeech()
        {
            if (speechActive)
            {
                StopSpeech();
                return;
            }
            string text = ReadingText();
            if (string.IsNullOrEmpty(text) || text.Trim().Length == 0)
            {
                statusLabel.Text = "没有可朗读的英文。";
                return;
            }
            if (SelectedEngine() == "system") StartSystemSpeech(text);
            else StartDeepSeekSpeech(text);
        }

        private void StartDeepSeekSpeech(string text)
        {
            string trimmed = text.Trim();
            if (trimmed.Length > 5000)
            {
                statusBeforeSpeech = null;
                statusLabel.Text = "一次最多朗读 5000 个字符。";
                return;
            }
            speechId++;
            int id = speechId;
            speechActive = true;
            speakButton.Text = "停止";
            statusBeforeSpeech = statusLabel.Text;
            statusLabel.Text = "正在获取 DeepSeek 语音…";
            Bridge.Speak(trimmed, delegate(byte[] audio, string error)
            {
                Program.Post(delegate
                {
                    if (id != speechId) return;
                    if (error != null)
                    {
                        FailSpeech(error);
                        return;
                    }
                    PlayWav(audio, id);
                });
            });
        }

        private void PlayWav(byte[] audio, int id)
        {
            try
            {
                MemoryStream stream = new MemoryStream(audio);
                SoundPlayer sound = new SoundPlayer(stream);
                sound.Load();
                player = sound;
                statusLabel.Text = "正在使用 DeepSeek 语音朗读…";
                ThreadPool.QueueUserWorkItem(delegate
                {
                    string error = null;
                    try { sound.PlaySync(); }
                    catch (Exception exception) { error = exception.Message; }
                    Program.Post(delegate
                    {
                        if (id != speechId) return;
                        if (error != null)
                        {
                            FailSpeech(error);
                            return;
                        }
                        FinishSpeech();
                    });
                });
            }
            catch (Exception error)
            {
                FailSpeech("无法播放 DeepSeek 语音：" + error.Message);
            }
        }

        private void StartSystemSpeech(string text)
        {
            try
            {
                speechId++;
                int id = speechId;
                SpeechSynthesizer synth = new SpeechSynthesizer();
                string language = SpeechLanguageFor(text);
                string prefix = language.Split('-')[0];
                VoiceInfo chosen = null;

                foreach (InstalledVoice installed in synth.GetInstalledVoices())
                {
                    if (!installed.Enabled) continue;
                    string culture = installed.VoiceInfo.Culture.Name;
                    if (culture.StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
                    {
                        chosen = installed.VoiceInfo;
                        break;
                    }
                }
                if (chosen == null)
                {
                    foreach (InstalledVoice installed in synth.GetInstalledVoices())
                    {
                        if (!installed.Enabled) continue;
                        chosen = installed.VoiceInfo;
                        break;
                    }
                }
                if (chosen == null)
                {
                    synth.Dispose();
                    FailSpeech("系统没有可用的语音。");
                    return;
                }

                synth.SelectVoice(chosen.Name);
                synth.Rate = 0;
                synth.Volume = 100;
                synth.SpeakCompleted += delegate(object sender, SpeakCompletedEventArgs e)
                {
                    Program.Post(delegate
                    {
                        if (id != speechId) return;
                        if (e.Error != null)
                        {
                            FailSpeech(e.Error.Message);
                            return;
                        }
                        if (e.Cancelled) return;
                        FinishSpeech();
                    });
                };
                synthesizer = synth;
                speechActive = true;
                speakButton.Text = "停止";
                statusBeforeSpeech = statusLabel.Text;
                statusLabel.Text = "正在使用系统语音朗读…";
                synth.SpeakAsync(text);
            }
            catch (Exception error)
            {
                FailSpeech("系统语音不可用：" + error.Message);
            }
        }

        private void StopSpeech()
        {
            speechId++;
            StopSpeechCore();
            speechActive = false;
            speakButton.Text = "朗读";
            if (statusBeforeSpeech != null)
            {
                statusLabel.Text = statusBeforeSpeech;
                statusBeforeSpeech = null;
            }
        }

        private void StopSpeechCore()
        {
            if (player != null)
            {
                try { player.Stop(); } catch { }
                player = null;
            }
            if (synthesizer != null)
            {
                try { synthesizer.SpeakAsyncCancelAll(); } catch { }
                try { synthesizer.Dispose(); } catch { }
                synthesizer = null;
            }
        }

        private void FinishSpeech()
        {
            StopSpeechCore();
            speechActive = false;
            speakButton.Text = "朗读";
            if (statusBeforeSpeech != null)
            {
                statusLabel.Text = statusBeforeSpeech;
                statusBeforeSpeech = null;
            }
        }

        private void FailSpeech(string message)
        {
            speechId++;
            StopSpeechCore();
            speechActive = false;
            speakButton.Text = "朗读";
            statusBeforeSpeech = null;
            statusLabel.Text = "朗读失败：" + message;
            Log.Write("speech failed: " + message);
        }

        private void OnFormClosing(object sender, FormClosingEventArgs e)
        {
            if (!AllowClose)
            {
                e.Cancel = true;
                StopSpeech();
                Hide();
                return;
            }
            StopSpeech();
            StopSpeechCore();
        }
    }

    internal sealed class TranslateApp
    {
        private FloatingButtonForm floating;
        private TranslationForm panel;
        private NotifyIcon tray;
        private ContextMenuStrip trayMenu;
        private ToolStripMenuItem autoItem;
        private IntPtr hook = IntPtr.Zero;
        private Native.LowLevelMouseProc hookProc;
        private System.Windows.Forms.Timer captureTimer;
        private bool mouseDown;
        private Point mouseDownPoint;
        private bool hasLastClick;
        private DateTime lastClickAt = DateTime.MinValue;
        private Point lastClickPoint;
        private Point pendingAnchor;
        private string latestText;
        private Point latestAnchor;
        private string lastSelection = "";
        private DateTime lastSelectionAt = DateTime.MinValue;
        private bool busy;
        private bool disposed;

        public void Start()
        {
            Preferences.Load();
            floating = new FloatingButtonForm();
            floating.Clicked += OnFloatingClicked;
            panel = new TranslationForm();
            panel.Icon = AppIcon.Get();

            trayMenu = new ContextMenuStrip();
            autoItem = new ToolStripMenuItem("划词即译");
            autoItem.CheckOnClick = true;
            autoItem.Checked = Preferences.Automatic;
            autoItem.Click += delegate
            {
                Preferences.Automatic = autoItem.Checked;
                Preferences.Save();
                panel.SetAutomaticFromMenu(Preferences.Automatic);
                if (!Preferences.Automatic) floating.Hide();
            };
            trayMenu.Items.Add(autoItem);
            trayMenu.Items.Add(new ToolStripSeparator());
            ToolStripMenuItem exitItem = new ToolStripMenuItem("退出");
            exitItem.Click += delegate { Quit(); };
            trayMenu.Items.Add(exitItem);
            trayMenu.Opening += delegate { autoItem.Checked = Preferences.Automatic; };

            tray = new NotifyIcon();
            tray.Icon = AppIcon.Get();
            tray.Text = "DSH 划词翻译";
            tray.ContextMenuStrip = trayMenu;
            tray.Visible = true;

            captureTimer = new System.Windows.Forms.Timer();
            captureTimer.Interval = 140;
            captureTimer.Tick += OnCaptureTimer;

            hookProc = new Native.LowLevelMouseProc(MouseHook);
            hook = Native.SetWindowsHookEx(
                Native.WH_MOUSE_LL,
                hookProc,
                Native.GetModuleHandle(null),
                0);
            if (hook == IntPtr.Zero)
            {
                Log.Write("SetWindowsHookEx failed: " + Marshal.GetLastWin32Error());
            }
            Log.Write("started pid=" + Process.GetCurrentProcess().Id);
        }

        private IntPtr MouseHook(int nCode, IntPtr wParam, IntPtr lParam)
        {
            if (nCode >= 0)
            {
                try
                {
                    int message = unchecked((int)wParam.ToInt64());
                    if (message == Native.WM_LBUTTONDOWN || message == Native.WM_LBUTTONUP)
                    {
                        Native.MSLLHOOKSTRUCT info = (Native.MSLLHOOKSTRUCT)Marshal.PtrToStructure(
                            lParam, typeof(Native.MSLLHOOKSTRUCT));
                        Point point = new Point(info.pt.X, info.pt.Y);
                        HandleMouse(message, point);
                    }
                }
                catch (Exception error)
                {
                    Log.Write("mouse hook: " + error.Message);
                }
            }
            return Native.CallNextHookEx(hook, nCode, wParam, lParam);
        }

        private void HandleMouse(int message, Point point)
        {
            if (message == Native.WM_LBUTTONDOWN)
            {
                mouseDown = false;
                if (captureTimer.Enabled) captureTimer.Stop();
                if (floating.Visible && !floating.Bounds.Contains(point)) floating.Hide();
                if (Native.PointIsOurs(point.X, point.Y))
                {
                    hasLastClick = false;
                    return;
                }
                mouseDown = true;
                mouseDownPoint = point;
                return;
            }

            if (message != Native.WM_LBUTTONUP || !mouseDown) return;
            mouseDown = false;
            if (Native.PointIsOurs(point.X, point.Y)) return;

            int dx = point.X - mouseDownPoint.X;
            int dy = point.Y - mouseDownPoint.Y;
            bool drag = (dx * dx + dy * dy) > 25;
            bool doubleClick = false;
            DateTime now = DateTime.UtcNow;
            if (!drag)
            {
                double elapsed = (now - lastClickAt).TotalMilliseconds;
                if (hasLastClick &&
                    elapsed <= SystemInformation.DoubleClickTime &&
                    Math.Abs(point.X - lastClickPoint.X) <= SystemInformation.DoubleClickSize.Width &&
                    Math.Abs(point.Y - lastClickPoint.Y) <= SystemInformation.DoubleClickSize.Height)
                {
                    doubleClick = true;
                    hasLastClick = false;
                }
                else
                {
                    hasLastClick = true;
                    lastClickAt = now;
                    lastClickPoint = point;
                }
            }
            else
            {
                hasLastClick = false;
            }
            if (drag || doubleClick)
            {
                pendingAnchor = point;
                captureTimer.Stop();
                captureTimer.Interval = 150;
                captureTimer.Start();
            }
        }

        private void OnCaptureTimer(object sender, EventArgs e)
        {
            captureTimer.Stop();
            if (busy) return;
            busy = true;
            try
            {
                uint foregroundPid = 0;
                Native.GetWindowThreadProcessId(Native.GetForegroundWindow(), out foregroundPid);
                if (foregroundPid == (uint)Process.GetCurrentProcess().Id) return;
                if (IsTerminalProcess(foregroundPid))
                {
                    Log.Write("capture skipped: terminal foreground");
                    return;
                }

                string text = SelectionCapture.CaptureCopy();
                if (text == null) return;
                text = text.Trim();
                if (text.Length < 2) return;
                if (text == lastSelection && (DateTime.UtcNow - lastSelectionAt).TotalSeconds < 1.5) return;

                lastSelection = text;
                lastSelectionAt = DateTime.UtcNow;
                latestText = text;
                latestAnchor = pendingAnchor;
                Log.Write("selection chars=" + text.Length + " automatic=" + Preferences.Automatic);
                if (Preferences.Automatic)
                {
                    floating.Hide();
                    panel.Present(text, pendingAnchor);
                }
                else
                {
                    floating.ShowNear(pendingAnchor);
                }
            }
            catch (Exception error)
            {
                Log.Write("capture error: " + error);
            }
            finally
            {
                busy = false;
            }
        }

        private static bool IsTerminalProcess(uint pid)
        {
            try
            {
                string name = Process.GetProcessById((int)pid).ProcessName.ToLowerInvariant();
                string[] terminals = new string[]
                {
                    "windowsterminal", "openconsole", "conhost", "cmd", "powershell", "pwsh",
                    "mintty", "alacritty", "wezterm-gui", "kitty", "hyper",
                };
                foreach (string terminal in terminals)
                {
                    if (name == terminal) return true;
                }
            }
            catch
            {
                // the process can exit between the hook and this lookup
            }
            return false;
        }

        private void OnFloatingClicked(object sender, EventArgs e)
        {
            floating.Hide();
            if (!string.IsNullOrEmpty(latestText)) panel.Present(latestText, latestAnchor);
        }

        public void Quit()
        {
            Shutdown();
            Application.Exit();
        }

        public void Shutdown()
        {
            if (disposed) return;
            disposed = true;
            try
            {
                if (hook != IntPtr.Zero) Native.UnhookWindowsHookEx(hook);
            }
            catch { }
            hook = IntPtr.Zero;
            try
            {
                if (captureTimer != null)
                {
                    captureTimer.Stop();
                    captureTimer.Dispose();
                }
            }
            catch { }
            try
            {
                if (panel != null)
                {
                    panel.AllowClose = true;
                    panel.Close();
                }
            }
            catch { }
            try
            {
                if (floating != null) floating.Close();
            }
            catch { }
            try
            {
                if (tray != null)
                {
                    tray.Visible = false;
                    tray.Dispose();
                }
            }
            catch { }
            try
            {
                if (trayMenu != null) trayMenu.Dispose();
            }
            catch { }
            Log.Write("stopped");
        }
    }
}
