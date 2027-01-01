param(
    [ValidateSet('launch', 'server')]
    [string]$Mode,
    [string]$PipeName,
    [int]$OwnerPid = 0
)

$ErrorActionPreference = 'Stop'

if ($Mode -eq 'launch') {
    $arguments = "-NoProfile -NonInteractive -WindowStyle Hidden -STA -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Mode server -PipeName `"$PipeName`" -OwnerPid $OwnerPid"
    Start-Process -FilePath 'powershell.exe' -ArgumentList $arguments -WorkingDirectory $PSScriptRoot -WindowStyle Hidden
    exit
}

try { [System.IO.Directory]::SetCurrentDirectory($PSScriptRoot) } catch {}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -ReferencedAssemblies 'System.Windows.Forms', 'System.Drawing', 'System.Web.Extensions' -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading.Tasks;
using System.Web.Script.Serialization;
using System.Windows.Forms;

public static class UoscWin32
{
    [StructLayout(LayoutKind.Sequential)]
    public struct RECT { public int Left; public int Top; public int Right; public int Bottom; }

    [StructLayout(LayoutKind.Sequential)]
    public struct POINT { public int X; public int Y; }

    [DllImport("user32.dll")]
    public static extern bool GetClientRect(IntPtr hwnd, out RECT rect);

    [DllImport("user32.dll")]
    public static extern bool GetWindowRect(IntPtr hwnd, out RECT rect);

    [DllImport("user32.dll")]
    public static extern bool ClientToScreen(IntPtr hwnd, ref POINT point);

    [DllImport("user32.dll")]
    public static extern bool IsIconic(IntPtr hwnd);

    [DllImport("user32.dll")]
    public static extern IntPtr GetAncestor(IntPtr hwnd, uint flags);

    [DllImport("user32.dll")]
    public static extern bool SetForegroundWindow(IntPtr hWnd);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern IntPtr SendMessage(IntPtr hWnd, int msg, IntPtr wParam, string lParam);

    [DllImport("user32.dll")]
    public static extern bool SetProcessDPIAware();

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool SetProcessDpiAwarenessContext(IntPtr value);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool SetWindowPos(IntPtr hwnd, IntPtr insertAfter, int x, int y, int cx, int cy, uint flags);

    [DllImport("dwmapi.dll")]
    public static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int attrValue, int attrSize);

    public const uint SWP_NOSIZE = 0x0001;
    public const uint SWP_NOACTIVATE = 0x0010;
    public const uint SWP_SHOWWINDOW = 0x0040;
    public const uint GA_ROOT = 2;
    public const int EM_SETCUEBANNER = 0x1501;
    public const int DWMWA_USE_IMMERSIVE_DARK_MODE = 20;
    public const int DWMWA_WINDOW_CORNER_PREFERENCE = 33;
    public const int DWMWA_BORDER_COLOR = 34;
    public const int DWMWCP_ROUND = 2;
    public const int DWMWCP_ROUNDSMALL = 3;

    public static IntPtr GetRootWindow(IntPtr hwnd)
    {
        if (hwnd == IntPtr.Zero) return IntPtr.Zero;
        IntPtr root = GetAncestor(hwnd, GA_ROOT);
        return root == IntPtr.Zero ? hwnd : root;
    }

    public static void ApplyWin11Chrome(IntPtr hwnd, int cornerPref, int borderColor)
    {
        try
        {
            int dark = 1;
            DwmSetWindowAttribute(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, ref dark, sizeof(int));
            int pref = cornerPref;
            DwmSetWindowAttribute(hwnd, DWMWA_WINDOW_CORNER_PREFERENCE, ref pref, sizeof(int));
            if (borderColor != 0)
            {
                int bc = borderColor;
                DwmSetWindowAttribute(hwnd, DWMWA_BORDER_COLOR, ref bc, sizeof(int));
            }
        }
        catch { }
    }

    public static void SetPlaceholder(TextBox tb, string text)
    {
        try
        {
            if (tb.IsHandleCreated)
                SendMessage(tb.Handle, EM_SETCUEBANNER, (IntPtr)1, text);
        }
        catch { }
    }
}

public sealed class UoscTooltipForm : Form
{
    private const int WM_MOUSEACTIVATE = 0x0021;
    private const int WM_NCHITTEST = 0x0084;
    private const int MA_NOACTIVATE = 3;
    private const int HTTRANSPARENT = -1;
    private const int WS_EX_NOACTIVATE = 0x08000000;
    private const int WS_EX_TOOLWINDOW = 0x00000080;

    public Label TextLabel { get; private set; }
    private Font ownedTextFont;
    private float ownedTextFontSize;
    private readonly Pen borderPen = new Pen(Color.FromArgb(72, 72, 82), 1f);

    public UoscTooltipForm()
    {
        FormBorderStyle = FormBorderStyle.None;
        ShowInTaskbar = false;
        StartPosition = FormStartPosition.Manual;
        BackColor = Color.FromArgb(24, 24, 28);
        Opacity = 0.95;
        TopMost = false;
        DoubleBuffered = true;

        TextLabel = new Label();
        TextLabel.AutoSize = false;
        TextLabel.ForeColor = Color.FromArgb(238, 238, 242);
        TextLabel.BackColor = BackColor;
        TextLabel.TextAlign = ContentAlignment.MiddleLeft;
        TextLabel.UseCompatibleTextRendering = false;
        Controls.Add(TextLabel);
    }

    protected override void OnHandleCreated(EventArgs e)
    {
        base.OnHandleCreated(e);
        UoscWin32.ApplyWin11Chrome(Handle, UoscWin32.DWMWCP_ROUNDSMALL, 0x00524848);
    }

    protected override void OnPaint(PaintEventArgs e)
    {
        base.OnPaint(e);
        e.Graphics.DrawRectangle(borderPen, 0, 0, Width - 1, Height - 1);
    }

    public void SetTextFont(float pointSize)
    {
        if (ownedTextFont != null && Math.Abs(ownedTextFontSize - pointSize) < 0.05f) return;

        Font nextFont;
        try { nextFont = new Font("Microsoft YaHei UI", pointSize, FontStyle.Regular, GraphicsUnit.Point); }
        catch { nextFont = new Font(FontFamily.GenericSansSerif, pointSize, FontStyle.Regular, GraphicsUnit.Point); }

        Font previousFont = ownedTextFont;
        ownedTextFont = nextFont;
        ownedTextFontSize = pointSize;
        TextLabel.Font = nextFont;
        if (previousFont != null) previousFont.Dispose();
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing)
        {
            if (ownedTextFont != null)
            {
                ownedTextFont.Dispose();
                ownedTextFont = null;
            }
            borderPen.Dispose();
        }
        base.Dispose(disposing);
    }

    protected override bool ShowWithoutActivation { get { return true; } }

    protected override CreateParams CreateParams
    {
        get
        {
            CreateParams parameters = base.CreateParams;
            parameters.ExStyle |= WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW;
            return parameters;
        }
    }

    protected override void WndProc(ref Message message)
    {
        if (message.Msg == WM_MOUSEACTIVATE)
        {
            message.Result = (IntPtr)MA_NOACTIVATE;
            return;
        }
        if (message.Msg == WM_NCHITTEST)
        {
            message.Result = (IntPtr)HTTRANSPARENT;
            return;
        }
        base.WndProc(ref message);
    }
}

public sealed class HostedDanmakuBarForm : Form
{
    private readonly TextBox _input;
    private readonly Label _counter;
    private readonly Button _sendBtn;
    private readonly bool _isVideo;
    private readonly int _maxLen;
    private readonly Color[] _palette = new Color[]
    {
        Color.FromArgb(255, 255, 255),
        Color.FromArgb(255, 102, 153),
        Color.FromArgb(0, 161, 214),
        Color.FromArgb(255, 224, 102),
        Color.FromArgb(82, 196, 26),
        Color.FromArgb(255, 77, 79),
    };
    private readonly Panel[] _colorDots;
    private readonly Button[] _modeBtns;
    private readonly int[] _modeValues = new int[] { 1, 5, 4 };
    private readonly string[] _modeLabels = new string[] { "滚动", "顶部", "底部" };

    public int SelectedColor { get; private set; }
    public int SelectedMode { get; private set; }
    public bool Submitted { get; private set; }
    public string InputText { get { return _input.Text ?? String.Empty; } }

    public HostedDanmakuBarForm(string header, string draft, bool isVideo, int maxLen, int initialColor, int initialMode, IntPtr ownerHwnd)
    {
        _isVideo = isVideo;
        _maxLen = maxLen;
        SelectedColor = initialColor > 0 ? initialColor : 16777215;
        SelectedMode = (initialMode == 4 || initialMode == 5) ? initialMode : 1;
        Submitted = false;

        int barW = isVideo ? 600 : 540;
        int barH = 92;

        FormBorderStyle = FormBorderStyle.None;
        ShowInTaskbar = false;
        TopMost = true;
        StartPosition = FormStartPosition.Manual;
        Size = new Size(barW, barH);
        BackColor = Color.FromArgb(22, 24, 30);
        ForeColor = Color.FromArgb(240, 242, 246);
        Font = new Font("Microsoft YaHei UI", 9.5f, FontStyle.Regular);
        KeyPreview = true;
        DoubleBuffered = true;

        var headerLabel = new Label
        {
            Text = header,
            AutoSize = true,
            Location = new Point(14, 10),
            ForeColor = Color.FromArgb(196, 202, 214),
            Font = new Font("Microsoft YaHei UI", 8.8f, FontStyle.Bold),
            BackColor = Color.Transparent,
        };
        Controls.Add(headerLabel);

        _modeBtns = new Button[3];
        if (_isVideo)
        {
            int mx = 196;
            for (int i = 0; i < 3; i++)
            {
                int modeVal = _modeValues[i];
                var mb = new Button
                {
                    Text = _modeLabels[i],
                    Size = new Size(44, 22),
                    Location = new Point(mx + i * 48, 7),
                    FlatStyle = FlatStyle.Flat,
                    Font = new Font("Microsoft YaHei UI", 8.2f, FontStyle.Regular),
                    Cursor = Cursors.Hand,
                    TabStop = false,
                };
                mb.FlatAppearance.BorderSize = 1;
                mb.Click += delegate { SelectedMode = modeVal; RefreshModeButtons(); _input.Focus(); };
                _modeBtns[i] = mb;
                Controls.Add(mb);
            }
            RefreshModeButtons();
        }

        _colorDots = new Panel[_palette.Length];
        int dotStartX = barW - 76 - _palette.Length * 22;
        for (int i = 0; i < _palette.Length; i++)
        {
            int rgb = (_palette[i].R << 16) | (_palette[i].G << 8) | _palette[i].B;
            var dot = new Panel
            {
                Size = new Size(16, 16),
                Location = new Point(dotStartX + i * 22, 10),
                BackColor = _palette[i],
                Cursor = Cursors.Hand,
                Tag = rgb,
            };
            dot.Paint += delegate(object s, PaintEventArgs e)
            {
                var p = (Panel)s;
                bool active = ((int)p.Tag == SelectedColor);
                using (var pen = new Pen(active ? Color.FromArgb(0, 161, 214) : Color.FromArgb(72, 76, 88), active ? 2f : 1f))
                {
                    e.Graphics.DrawRectangle(pen, 0, 0, p.Width - 1, p.Height - 1);
                }
            };
            dot.Click += delegate(object s, EventArgs e)
            {
                SelectedColor = (int)((Panel)s).Tag;
                RefreshColorDots();
                _input.Focus();
            };
            _colorDots[i] = dot;
            Controls.Add(dot);
        }

        _counter = new Label
        {
            Text = "0/" + _maxLen,
            Size = new Size(60, 18),
            Location = new Point(barW - 72, 10),
            TextAlign = ContentAlignment.MiddleRight,
            ForeColor = Color.FromArgb(148, 154, 166),
            Font = new Font("Microsoft YaHei UI", 8.2f, FontStyle.Regular),
            BackColor = Color.Transparent,
        };
        Controls.Add(_counter);

        int sendW = 84;
        int inputWrapW = barW - 14 - 14 - sendW - 10;
        var inputWrap = new Panel
        {
            Location = new Point(14, 38),
            Size = new Size(inputWrapW, 38),
            BackColor = Color.FromArgb(32, 35, 44),
        };
        inputWrap.Paint += delegate(object s, PaintEventArgs e)
        {
            using (var pen = new Pen(Color.FromArgb(0, 161, 214), 1f))
            {
                e.Graphics.DrawRectangle(pen, 0, 0, inputWrap.Width - 1, inputWrap.Height - 1);
            }
        };

        _input = new TextBox
        {
            BorderStyle = BorderStyle.None,
            BackColor = Color.FromArgb(32, 35, 44),
            ForeColor = Color.FromArgb(245, 247, 250),
            Font = new Font("Microsoft YaHei UI", 11f, FontStyle.Regular),
            Location = new Point(10, 9),
            Size = new Size(inputWrapW - 20, 22),
            MaxLength = _maxLen,
            Text = draft ?? String.Empty,
        };
        _input.TextChanged += delegate { UpdateCounter(); };
        _input.KeyDown += delegate(object s, KeyEventArgs e)
        {
            if (e.KeyCode == Keys.Enter)
            {
                e.SuppressKeyPress = true;
                TrySubmit();
            }
            else if (e.KeyCode == Keys.Escape)
            {
                e.SuppressKeyPress = true;
                Submitted = false;
                Close();
            }
        };
        inputWrap.Controls.Add(_input);
        Controls.Add(inputWrap);

        _sendBtn = new Button
        {
            Text = "发送",
            Size = new Size(sendW, 38),
            Location = new Point(14 + inputWrapW + 10, 38),
            FlatStyle = FlatStyle.Flat,
            BackColor = Color.FromArgb(0, 161, 214),
            ForeColor = Color.White,
            Font = new Font("Microsoft YaHei UI", 10f, FontStyle.Bold),
            Cursor = Cursors.Hand,
        };
        _sendBtn.FlatAppearance.BorderSize = 0;
        _sendBtn.FlatAppearance.MouseOverBackColor = Color.FromArgb(18, 178, 230);
        _sendBtn.Click += delegate { TrySubmit(); };
        Controls.Add(_sendBtn);

        PositionAtOwnerBottom(ownerHwnd, barW, barH);
        UpdateCounter();

        Shown += delegate
        {
            UoscWin32.ApplyWin11Chrome(Handle, UoscWin32.DWMWCP_ROUND, 0);
            UoscWin32.SetPlaceholder(_input, "发一条友善的弹幕见证当下（Enter 发送，Esc 取消）");
            UoscWin32.SetForegroundWindow(Handle);
            Activate();
            _input.Focus();
            _input.SelectionStart = _input.Text.Length;
            _input.SelectionLength = 0;
        };
        Deactivate += delegate
        {
            if (!Submitted) Close();
        };
    }

    private void PositionAtOwnerBottom(IntPtr rawOwner, int barW, int barH)
    {
        Rectangle targetArea = Screen.PrimaryScreen.WorkingArea;
        IntPtr root = UoscWin32.GetRootWindow(rawOwner);
        if (root != IntPtr.Zero)
        {
            UoscWin32.RECT r;
            if (UoscWin32.GetWindowRect(root, out r) && (r.Right - r.Left) > 200 && (r.Bottom - r.Top) > 160)
            {
                int x = r.Left + ((r.Right - r.Left) - barW) / 2;
                int y = r.Bottom - barH - 76;
                var scr = Screen.FromPoint(new Point(Math.Max(0, x), Math.Max(0, y))).WorkingArea;
                x = Math.Max(scr.Left + 8, Math.Min(x, scr.Right - barW - 8));
                y = Math.Max(scr.Top + 8, Math.Min(y, scr.Bottom - barH - 8));
                Location = new Point(x, y);
                return;
            }
        }
        Location = new Point(targetArea.Left + (targetArea.Width - barW) / 2, targetArea.Bottom - barH - 90);
    }

    protected override void OnPaint(PaintEventArgs e)
    {
        base.OnPaint(e);
        using (var pen = new Pen(Color.FromArgb(62, 66, 78), 1f))
        {
            e.Graphics.DrawRectangle(pen, 0, 0, Width - 1, Height - 1);
        }
    }

    private void RefreshModeButtons()
    {
        for (int i = 0; i < _modeBtns.Length; i++)
        {
            if (_modeBtns[i] == null) continue;
            bool active = (_modeValues[i] == SelectedMode);
            _modeBtns[i].BackColor = active ? Color.FromArgb(0, 161, 214) : Color.FromArgb(34, 38, 48);
            _modeBtns[i].ForeColor = active ? Color.White : Color.FromArgb(186, 192, 204);
            _modeBtns[i].FlatAppearance.BorderColor = active ? Color.FromArgb(0, 161, 214) : Color.FromArgb(62, 66, 78);
        }
    }

    private void RefreshColorDots()
    {
        foreach (var dot in _colorDots)
        {
            if (dot != null) dot.Invalidate();
        }
    }

    private void UpdateCounter()
    {
        int len = _input.Text.Length;
        _counter.Text = len + "/" + _maxLen;
        _counter.ForeColor = (len >= _maxLen - 4) ? Color.FromArgb(255, 190, 85) : Color.FromArgb(148, 154, 166);
    }

    private void TrySubmit()
    {
        if (String.IsNullOrWhiteSpace(_input.Text))
        {
            _input.Focus();
            return;
        }
        Submitted = true;
        Close();
    }
}

public sealed class HostedDarkInputDialog : Form
{
    private readonly Pen formBorderPen = new Pen(Color.FromArgb(78, 78, 92), 1f);
    private readonly TextBox inputBox;
    public string ResultText { get; private set; }
    public bool Accepted { get; private set; }

    public HostedDarkInputDialog(string title, string subtitle, string initial, string hint, IntPtr ownerHwnd, bool password)
    {
        FormBorderStyle = FormBorderStyle.None;
        ShowInTaskbar = false;
        StartPosition = FormStartPosition.Manual;
        BackColor = Color.FromArgb(26, 26, 32);
        ForeColor = Color.FromArgb(242, 242, 246);
        TopMost = true;
        DoubleBuffered = true;
        KeyPreview = true;

        bool hasSubtitle = !String.IsNullOrWhiteSpace(subtitle);
        int width = 460;
        int pad = 18;
        int y = pad;

        var titleLabel = new Label
        {
            Text = title,
            Font = new Font("Microsoft YaHei UI", 11f, FontStyle.Bold, GraphicsUnit.Point),
            ForeColor = Color.FromArgb(245, 245, 250),
            BackColor = BackColor,
            AutoSize = false,
            Location = new Point(pad, y),
            Size = new Size(width - pad * 2, 24),
        };
        Controls.Add(titleLabel);
        y += 26;

        if (hasSubtitle)
        {
            var subLabel = new Label
            {
                Text = subtitle,
                Font = new Font("Microsoft YaHei UI", 8.8f, FontStyle.Regular, GraphicsUnit.Point),
                ForeColor = Color.FromArgb(156, 158, 170),
                BackColor = BackColor,
                AutoSize = false,
                AutoEllipsis = true,
                Location = new Point(pad, y),
                Size = new Size(width - pad * 2, 20),
            };
            Controls.Add(subLabel);
            y += 24;
        }
        else
        {
            y += 4;
        }

        var boxWrap = new Panel
        {
            BackColor = Color.FromArgb(38, 38, 46),
            Location = new Point(pad, y),
            Size = new Size(width - pad * 2, 34),
        };
        boxWrap.Paint += delegate(object s, PaintEventArgs e)
        {
            using (var p = new Pen(Color.FromArgb(124, 114, 186), 1.5f))
                e.Graphics.DrawRectangle(p, 0, 0, boxWrap.Width - 1, boxWrap.Height - 1);
        };
        Controls.Add(boxWrap);

        inputBox = new TextBox
        {
            BorderStyle = BorderStyle.None,
            BackColor = Color.FromArgb(38, 38, 46),
            ForeColor = Color.FromArgb(246, 246, 250),
            Font = new Font("Microsoft YaHei UI", 10.5f, FontStyle.Regular, GraphicsUnit.Point),
            Location = new Point(10, 7),
            Size = new Size(boxWrap.Width - 20, 22),
            Text = initial ?? String.Empty,
            ImeMode = password ? ImeMode.Disable : ImeMode.On,
            UseSystemPasswordChar = password,
        };
        boxWrap.Controls.Add(inputBox);
        y += 42;

        var hintLabel = new Label
        {
            Text = hint,
            Font = new Font("Microsoft YaHei UI", 8.5f, FontStyle.Regular, GraphicsUnit.Point),
            ForeColor = Color.FromArgb(142, 144, 156),
            BackColor = BackColor,
            AutoSize = false,
            Location = new Point(pad, y),
            Size = new Size(width - pad * 2 - 156, 28),
            TextAlign = ContentAlignment.MiddleLeft,
        };
        Controls.Add(hintLabel);

        var btnCancel = CreateActionButton("取消", false);
        btnCancel.Location = new Point(width - pad - 148, y);
        btnCancel.Click += delegate { Accepted = false; Close(); };
        Controls.Add(btnCancel);

        var btnSave = CreateActionButton("保存", true);
        btnSave.Location = new Point(width - pad - 70, y);
        btnSave.Click += delegate { Confirm(); };
        Controls.Add(btnSave);

        ClientSize = new Size(width, y + 30 + pad);

        KeyDown += delegate(object s, KeyEventArgs e)
        {
            if (e.KeyCode == Keys.Escape)
            {
                e.Handled = true;
                e.SuppressKeyPress = true;
                Accepted = false;
                Close();
            }
            else if (e.KeyCode == Keys.Enter)
            {
                e.Handled = true;
                e.SuppressKeyPress = true;
                Confirm();
            }
        };

        Shown += delegate
        {
            UoscWin32.SetForegroundWindow(Handle);
            Activate();
            inputBox.Focus();
            inputBox.SelectionStart = 0;
            inputBox.SelectionLength = inputBox.Text.Length;
        };

        PositionNearOwner(ownerHwnd);
    }

    private Button CreateActionButton(string text, bool primary)
    {
        var btn = new Button
        {
            Text = text,
            FlatStyle = FlatStyle.Flat,
            BackColor = primary ? Color.FromArgb(110, 96, 190) : Color.FromArgb(42, 42, 50),
            ForeColor = Color.FromArgb(246, 246, 250),
            Font = new Font("Microsoft YaHei UI", 9f, FontStyle.Regular, GraphicsUnit.Point),
            Size = new Size(70, 28),
            Cursor = Cursors.Hand,
        };
        btn.FlatAppearance.BorderSize = 1;
        btn.FlatAppearance.BorderColor = primary ? Color.FromArgb(146, 132, 224) : Color.FromArgb(72, 72, 84);
        return btn;
    }

    private void Confirm()
    {
        ResultText = inputBox.Text ?? String.Empty;
        Accepted = true;
        Close();
    }

    private void PositionNearOwner(IntPtr rawOwner)
    {
        Rectangle area = Screen.PrimaryScreen.WorkingArea;
        int x = area.Left + (area.Width - Width) / 2;
        int y = area.Top + (area.Height - Height) / 2;

        IntPtr root = UoscWin32.GetRootWindow(rawOwner);
        if (root != IntPtr.Zero)
        {
            UoscWin32.RECT r;
            if (UoscWin32.GetWindowRect(root, out r) && (r.Right - r.Left) > 100 && (r.Bottom - r.Top) > 100)
            {
                int cx = (r.Left + r.Right) / 2;
                int cy = (r.Top + r.Bottom) / 2;
                area = Screen.FromPoint(new Point(cx, cy)).WorkingArea;
                x = cx - Width / 2;
                y = cy - Height / 2;
            }
        }
        x = Math.Max(area.Left + 8, Math.Min(x, area.Right - Width - 8));
        y = Math.Max(area.Top + 8, Math.Min(y, area.Bottom - Height - 8));
        Location = new Point(x, y);
    }

    protected override void OnHandleCreated(EventArgs e)
    {
        base.OnHandleCreated(e);
        UoscWin32.ApplyWin11Chrome(Handle, UoscWin32.DWMWCP_ROUND, 0x005C4E4E);
    }

    protected override void OnPaint(PaintEventArgs e)
    {
        base.OnPaint(e);
        e.Graphics.DrawRectangle(formBorderPen, 0, 0, Width - 1, Height - 1);
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing) formBorderPen.Dispose();
        base.Dispose(disposing);
    }
}

public sealed class UoscWindowOwner : IWin32Window
{
    public IntPtr Handle { get; private set; }
    public UoscWindowOwner(IntPtr handle) { Handle = handle; }
}

public static class UoscNativeTooltip
{
    private static Form activeDialog = null;
    private static readonly JavaScriptSerializer JsonOut = new JavaScriptSerializer();

    public static void Run(string pipeName, int ownerPid)
    {
        EnableDpiAwareness();
        Application.EnableVisualStyles();
        var form = new UoscTooltipForm();
        IntPtr unusedHandle = form.Handle;

        var context = new ApplicationContext();
        form.FormClosed += delegate
        {
            CloseActiveDialog();
            context.ExitThread();
        };
        bool ownerAlive;
        Process ownerProcess = WatchOwnerExit(ownerPid, form, out ownerAlive);
        if (!ownerAlive)
        {
            if (ownerProcess != null) ownerProcess.Dispose();
            form.Dispose();
            return;
        }
        Task.Factory.StartNew(delegate { Serve(pipeName, form); }, TaskCreationOptions.LongRunning);
        Application.Run(context);
        if (ownerProcess != null) ownerProcess.Dispose();
    }

    private static void CloseActiveDialog()
    {
        if (activeDialog != null && !activeDialog.IsDisposed)
        {
            try { activeDialog.Close(); } catch { }
        }
        activeDialog = null;
    }

    private static void EnableDpiAwareness()
    {
        try { UoscWin32.SetProcessDpiAwarenessContext(new IntPtr(-4)); }
        catch { try { UoscWin32.SetProcessDPIAware(); } catch { } }
    }

    private static Process WatchOwnerExit(int ownerPid, UoscTooltipForm form, out bool ownerAlive)
    {
        ownerAlive = true;
        if (ownerPid <= 0) return null;
        try
        {
            Process owner = Process.GetProcessById(ownerPid);
            owner.EnableRaisingEvents = true;
            owner.Exited += delegate
            {
                try
                {
                    if (!form.IsDisposed) form.BeginInvoke((Action)delegate { form.Close(); });
                }
                catch { }
            };
            // 堵死启动窗口竞态：若绑定事件瞬间父进程已退出，直接中止启动
            if (owner.HasExited)
            {
                ownerAlive = false;
                return owner;
            }
            return owner;
        }
        catch (ArgumentException)
        {
            // 父进程在 PowerShell 编译启动期间已退出，不再常驻
            ownerAlive = false;
            return null;
        }
        catch
        {
            return null;
        }
    }

    private static void WriteAtomicReply(string replyFile, Dictionary<string, object> payload)
    {
        if (String.IsNullOrEmpty(replyFile)) return;
        try
        {
            string json = JsonOut.Serialize(payload);
            string tmp = replyFile + ".tmp";
            File.WriteAllText(tmp, json, new UTF8Encoding(false));
            if (File.Exists(replyFile)) File.Delete(replyFile);
            File.Move(tmp, replyFile);
        }
        catch { }
    }

    private static void Serve(string pipeName, UoscTooltipForm form)
    {
        var serializer = new JavaScriptSerializer();
        while (!form.IsDisposed)
        {
            try
            {
                using (var pipe = new NamedPipeServerStream(pipeName, PipeDirection.In, 1, PipeTransmissionMode.Byte, PipeOptions.None))
                {
                    pipe.WaitForConnection();
                    using (var reader = new StreamReader(pipe, Encoding.ASCII))
                    {
                        string encoded = reader.ReadLine();
                        if (String.IsNullOrEmpty(encoded)) continue;
                        string json = Encoding.UTF8.GetString(Convert.FromBase64String(encoded));
                        var data = serializer.Deserialize<Dictionary<string, object>>(json);
                        form.BeginInvoke((Action)delegate { Apply(form, data); });
                    }
                }
            }
            catch
            {
                if (form.IsDisposed) return;
            }
        }
    }

    private static void OpenDanmakuDialog(UoscTooltipForm form, Dictionary<string, object> data)
    {
        form.Hide();
        if (activeDialog != null && !activeDialog.IsDisposed)
        {
            UoscWin32.SetForegroundWindow(activeDialog.Handle);
            activeDialog.Activate();
            return;
        }

        string mode = StringValue(data, "mode");
        bool isVideo = mode == "video";
        string header = StringValue(data, "header");
        if (String.IsNullOrWhiteSpace(header))
            header = isVideo ? "发送 Bilibili 视频弹幕" : "发送 Bilibili 直播弹幕";
        string draft = StringValue(data, "draft");
        int color = NumberValue(data, "color");
        int danmakuMode = NumberValue(data, "danmaku_mode");
        int maxLen = isVideo ? 100 : 40;
        long rawHandle;
        Int64.TryParse(StringValue(data, "window_id"), out rawHandle);
        string replyFile = StringValue(data, "reply_file");

        var dlg = new HostedDanmakuBarForm(header, draft, isVideo, maxLen, color, danmakuMode, new IntPtr(rawHandle));
        activeDialog = dlg;
        dlg.FormClosed += delegate
        {
            if (activeDialog == dlg) activeDialog = null;
            WriteAtomicReply(replyFile, new Dictionary<string, object>
            {
                { "submitted", dlg.Submitted },
                { "text", dlg.InputText },
                { "color", dlg.SelectedColor },
                { "mode", dlg.SelectedMode },
            });
            dlg.Dispose();
        };
        dlg.Show();
    }

    private static void OpenTextDialog(UoscTooltipForm form, Dictionary<string, object> data)
    {
        form.Hide();
        if (activeDialog != null && !activeDialog.IsDisposed)
        {
            UoscWin32.SetForegroundWindow(activeDialog.Handle);
            activeDialog.Activate();
            return;
        }

        string title = StringValue(data, "title");
        if (String.IsNullOrWhiteSpace(title)) title = "输入内容";
        string subtitle = StringValue(data, "subtitle");
        string initial = StringValue(data, "initial");
        string hint = StringValue(data, "hint");
        bool password = BoolValue(data, "password");
        if (String.IsNullOrWhiteSpace(hint)) hint = "按 Enter 保存，清空内容可删除备注，Esc 取消";
        long rawHandle;
        Int64.TryParse(StringValue(data, "window_id"), out rawHandle);
        string replyFile = StringValue(data, "reply_file");

        var dlg = new HostedDarkInputDialog(title, subtitle, initial, hint, new IntPtr(rawHandle), password);
        activeDialog = dlg;
        dlg.FormClosed += delegate
        {
            if (activeDialog == dlg) activeDialog = null;
            WriteAtomicReply(replyFile, new Dictionary<string, object>
            {
                { "accepted", dlg.Accepted },
                { "text", dlg.ResultText ?? String.Empty },
            });
            dlg.Dispose();
        };
        dlg.Show();
    }

    private static void Apply(UoscTooltipForm form, Dictionary<string, object> data)
    {
        string command = StringValue(data, "command");
        if (command == "shutdown")
        {
            form.Close();
            return;
        }
        if (command == "hide")
        {
            form.Hide();
            return;
        }
        if (command == "danmaku_input")
        {
            OpenDanmakuDialog(form, data);
            return;
        }
        if (command == "text_input")
        {
            OpenTextDialog(form, data);
            return;
        }
        if (command != "show") return;

        long rawHandle;
        if (!Int64.TryParse(StringValue(data, "window_id"), out rawHandle))
        {
            form.Hide();
            return;
        }
        IntPtr renderHwnd = new IntPtr(rawHandle);
        IntPtr ownerHwnd = UoscWin32.GetRootWindow(renderHwnd);
        UoscWin32.RECT client;
        UoscWin32.POINT origin = new UoscWin32.POINT();
        if (renderHwnd == IntPtr.Zero || ownerHwnd == IntPtr.Zero || UoscWin32.IsIconic(ownerHwnd) ||
            !UoscWin32.GetClientRect(renderHwnd, out client) || !UoscWin32.ClientToScreen(renderHwnd, ref origin))
        {
            form.Hide();
            return;
        }

        int osdWidth = Math.Max(1, NumberValue(data, "osd_width"));
        int osdHeight = Math.Max(1, NumberValue(data, "osd_height"));
        float scaleX = (client.Right - client.Left) / (float)osdWidth;
        float scaleY = (client.Bottom - client.Top) / (float)osdHeight;
        float scale = Math.Max(scaleX, scaleY);

        int right = origin.X + (int)Math.Round(NumberValue(data, "right") * scaleX);
        int left = origin.X + (int)Math.Round(NumberValue(data, "left") * scaleX);
        int top = origin.Y + (int)Math.Round(NumberValue(data, "top") * scaleY);
        int itemHeight = Math.Max(20, (int)Math.Round(NumberValue(data, "height") * scaleY));

        int stackLeft = data.ContainsKey("stack_left")
            ? origin.X + (int)Math.Round(NumberValue(data, "stack_left") * scaleX)
            : left;
        int stackTop = data.ContainsKey("stack_top")
            ? origin.Y + (int)Math.Round(NumberValue(data, "stack_top") * scaleY)
            : top;
        int stackBottom = data.ContainsKey("stack_bottom")
            ? origin.Y + (int)Math.Round(NumberValue(data, "stack_bottom") * scaleY)
            : top + itemHeight;

        string text = StringValue(data, "text");
        if (String.IsNullOrEmpty(text))
        {
            form.Hide();
            return;
        }

        Rectangle screen = Screen.FromPoint(new Point((left + right) / 2, top + itemHeight / 2)).WorkingArea;
        float pointSize = Math.Max(9.0f, Math.Min(13.5f, NumberValue(data, "font_size") * scale * 0.62f));
        form.SetTextFont(pointSize);

        int padX = Math.Max(10, (int)Math.Round(12 * scale));
        int padY = Math.Max(6, (int)Math.Round(8 * scale));
        int gap = Math.Max(6, (int)Math.Round(6 * scale));
        int maxWidth = Math.Min(460, Math.Max(260, screen.Width / 3));
        int minSideWidth = Math.Min(maxWidth, Math.Max(220, (int)Math.Round(230 * scale)));

        TextFormatFlags textFlags = TextFormatFlags.WordBreak | TextFormatFlags.TextBoxControl;
        Size measured = TextRenderer.MeasureText(text, form.TextLabel.Font,
            new Size(maxWidth - padX * 2, Int32.MaxValue), textFlags);
        int naturalWidth = Math.Min(maxWidth, Math.Max(120, measured.Width + padX * 2 + 8));

        int rightAvail = (screen.Right - 4) - (right + gap);
        int leftAvail = (stackLeft - gap) - (screen.Left + 4);
        bool isSubmenu = stackLeft < left - 20;

        int width = naturalWidth;
        int height;
        int x;
        int y;

        // 策略：
        // 1. 优先贴在当前菜单右侧（支持在 [minSideWidth, naturalWidth] 内弹性收窄换行，避免动辄隔着主菜单甩到最左侧）。
        // 2. 若当前处于子菜单且右侧实在放不下，优先尝试贴在当前子菜单正下方/正上方（保持视觉就近）。
        // 3. 否则放整个菜单栈最左侧（绝不遮挡父菜单），最后兜底放下方/上方。
        if (rightAvail >= Math.Min(naturalWidth, minSideWidth))
        {
            width = Math.Min(naturalWidth, rightAvail);
            Size wSize = TextRenderer.MeasureText(text, form.TextLabel.Font, new Size(width - padX * 2, Int32.MaxValue), textFlags);
            height = Math.Max((int)Math.Round(26 * scale), wSize.Height + padY * 2);
            x = right + gap;
            y = top + (itemHeight - height) / 2;
        }
        else if (isSubmenu)
        {
            width = Math.Min(naturalWidth, Math.Max(minSideWidth, screen.Width - 16));
            Size wSize = TextRenderer.MeasureText(text, form.TextLabel.Font, new Size(width - padX * 2, Int32.MaxValue), textFlags);
            height = Math.Max((int)Math.Round(26 * scale), wSize.Height + padY * 2);
            int belowAvail = (screen.Bottom - 4) - (stackBottom + gap);
            int aboveAvail = (stackTop - gap) - (screen.Top + 4);
            if (belowAvail >= height)
            {
                x = Math.Max(screen.Left + 4, Math.Min(left, screen.Right - width - 4));
                y = stackBottom + gap;
            }
            else if (aboveAvail >= height)
            {
                x = Math.Max(screen.Left + 4, Math.Min(left, screen.Right - width - 4));
                y = stackTop - gap - height;
            }
            else if (leftAvail >= Math.Min(naturalWidth, minSideWidth))
            {
                width = Math.Min(naturalWidth, leftAvail);
                wSize = TextRenderer.MeasureText(text, form.TextLabel.Font, new Size(width - padX * 2, Int32.MaxValue), textFlags);
                height = Math.Max((int)Math.Round(26 * scale), wSize.Height + padY * 2);
                x = stackLeft - gap - width;
                y = top + (itemHeight - height) / 2;
            }
            else
            {
                x = Math.Max(screen.Left + 4, Math.Min(left, screen.Right - width - 4));
                y = Math.Max(screen.Top + 4, Math.Min(stackBottom + gap, screen.Bottom - height - 4));
            }
        }
        else if (leftAvail >= Math.Min(naturalWidth, minSideWidth))
        {
            width = Math.Min(naturalWidth, leftAvail);
            Size wSize = TextRenderer.MeasureText(text, form.TextLabel.Font, new Size(width - padX * 2, Int32.MaxValue), textFlags);
            height = Math.Max((int)Math.Round(26 * scale), wSize.Height + padY * 2);
            x = stackLeft - gap - width;
            y = top + (itemHeight - height) / 2;
        }
        else
        {
            width = Math.Min(naturalWidth, Math.Max(minSideWidth, screen.Width - 16));
            Size wSize = TextRenderer.MeasureText(text, form.TextLabel.Font, new Size(width - padX * 2, Int32.MaxValue), textFlags);
            height = Math.Max((int)Math.Round(26 * scale), wSize.Height + padY * 2);
            x = Math.Max(screen.Left + 4, Math.Min(left, screen.Right - width - 4));
            if (stackBottom + gap + height <= screen.Bottom - 4)
                y = stackBottom + gap;
            else if (stackTop - gap - height >= screen.Top + 4)
                y = stackTop - gap - height;
            else
                y = top + (itemHeight - height) / 2;
        }
        x = Math.Max(screen.Left + 4, Math.Min(x, screen.Right - width - 4));
        y = Math.Max(screen.Top + 4, Math.Min(y, screen.Bottom - height - 4));

        form.Size = new Size(width, height);
        form.TextLabel.Location = new Point(padX, padY);
        form.TextLabel.Size = new Size(width - padX * 2, height - padY * 2);
        form.TextLabel.Text = text;
        if (!form.Visible) form.Show(new UoscWindowOwner(ownerHwnd));
        UoscWin32.SetWindowPos(form.Handle, IntPtr.Zero, x, y, 0, 0, UoscWin32.SWP_NOSIZE | UoscWin32.SWP_NOACTIVATE | UoscWin32.SWP_SHOWWINDOW);
        form.Invalidate();
    }

    private static int NumberValue(Dictionary<string, object> data, string key)
    {
        object value;
        if (!data.TryGetValue(key, out value) || value == null) return 0;
        try { return Convert.ToInt32(value); }
        catch { return 0; }
    }

    private static string StringValue(Dictionary<string, object> data, string key)
    {
        object value;
        return data.TryGetValue(key, out value) && value != null ? Convert.ToString(value) : String.Empty;
    }

    private static bool BoolValue(Dictionary<string, object> data, string key)
    {
        object value;
        if (!data.TryGetValue(key, out value) || value == null) return false;
        if (value is bool) return (bool)value;
        bool parsed;
        return Boolean.TryParse(Convert.ToString(value), out parsed) && parsed;
    }
}
'@

[UoscNativeTooltip]::Run($PipeName, $OwnerPid)
