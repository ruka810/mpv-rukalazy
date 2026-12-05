param(
    [Parameter(Mandatory = $false)] [string]$Mode = 'live',
    [Parameter(Mandatory = $false)] [string]$HeaderB64 = '',
    [Parameter(Mandatory = $false)] [string]$DraftB64 = '',
    [Parameter(Mandatory = $false)] [int]$Color = 16777215,
    [Parameter(Mandatory = $false)] [int]$DanmakuMode = 1,
    [Parameter(Mandatory = $false)] [long]$OwnerHwnd = 0
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

function Decode-Utf8Base64([string]$b64) {
    if ([string]::IsNullOrEmpty($b64)) { return '' }
    try {
        return [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($b64))
    } catch {
        return ''
    }
}

$headerText = Decode-Utf8Base64 $HeaderB64
$draftText = Decode-Utf8Base64 $DraftB64
$isVideo = ($Mode -eq 'video')
if ([string]::IsNullOrWhiteSpace($headerText)) {
    $headerText = if ($isVideo) { '发送 Bilibili 视频弹幕' } else { '发送 Bilibili 直播弹幕' }
}
$maxLen = if ($isVideo) { 100 } else { 40 }

$cs = @'
using System;
using System.Drawing;
using System.Runtime.InteropServices;
using System.Windows.Forms;

public static class DanmakuBarNative {
    [StructLayout(LayoutKind.Sequential)]
    public struct RECT { public int Left; public int Top; public int Right; public int Bottom; }

    [DllImport("user32.dll")]
    public static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);

    [DllImport("user32.dll")]
    public static extern bool SetForegroundWindow(IntPtr hWnd);

    [DllImport("dwmapi.dll")]
    public static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int attrValue, int attrSize);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern IntPtr SendMessage(IntPtr hWnd, int msg, IntPtr wParam, string lParam);

    public const int EM_SETCUEBANNER = 0x1501;

    public static void ApplyWin11Chrome(IntPtr hwnd) {
        try {
            int dark = 1;
            DwmSetWindowAttribute(hwnd, 20, ref dark, sizeof(int));
            int round = 2; // DWMWCP_ROUND
            DwmSetWindowAttribute(hwnd, 33, ref round, sizeof(int));
        } catch { }
    }

    public static void SetPlaceholder(TextBox tb, string text) {
        try {
            if (tb.IsHandleCreated) {
                SendMessage(tb.Handle, EM_SETCUEBANNER, (IntPtr)1, text);
            }
        } catch { }
    }
}

public class DanmakuBarForm : Form {
    private readonly TextBox _input;
    private readonly Label _counter;
    private readonly Button _sendBtn;
    private readonly bool _isVideo;
    private readonly int _maxLen;
    private readonly Color[] _palette = new Color[] {
        Color.FromArgb(255, 255, 255), // 白
        Color.FromArgb(255, 102, 153), // 粉
        Color.FromArgb(0, 161, 214),   // 蓝
        Color.FromArgb(255, 224, 102), // 黄
        Color.FromArgb(82, 196, 26),   // 绿
        Color.FromArgb(255, 77, 79),   // 红
    };
    private readonly Panel[] _colorDots;
    private readonly Button[] _modeBtns;
    private readonly int[] _modeValues = new int[] { 1, 5, 4 };
    private readonly string[] _modeLabels = new string[] { "滚动", "顶部", "底部" };

    public int SelectedColor { get; private set; }
    public int SelectedMode { get; private set; }
    public bool Submitted { get; private set; }
    public string InputText { get { return _input.Text; } }

    public DanmakuBarForm(string header, string draft, bool isVideo, int maxLen, int initialColor, int initialMode, long ownerHwnd) {
        _isVideo = isVideo;
        _maxLen = maxLen;
        SelectedColor = initialColor > 0 ? initialColor : 16777215;
        SelectedMode = (initialMode == 4 || initialMode == 5) ? initialMode : 1;
        Submitted = false;

        int barW = isVideo ? 600 : 540;
        int barH = 92;

        this.FormBorderStyle = FormBorderStyle.None;
        this.ShowInTaskbar = false;
        this.TopMost = true;
        this.StartPosition = FormStartPosition.Manual;
        this.Size = new Size(barW, barH);
        this.BackColor = Color.FromArgb(22, 24, 30);
        this.ForeColor = Color.FromArgb(240, 242, 246);
        this.Font = new Font("Microsoft YaHei UI", 9.5f, FontStyle.Regular);
        this.KeyPreview = true;
        this.DoubleBuffered = true;

        // 顶部状态与选项行
        var headerLabel = new Label {
            Text = header,
            AutoSize = true,
            Location = new Point(14, 10),
            ForeColor = Color.FromArgb(196, 202, 214),
            Font = new Font("Microsoft YaHei UI", 8.8f, FontStyle.Bold),
            BackColor = Color.Transparent,
        };
        this.Controls.Add(headerLabel);

        // 视频模式显示 滚动/顶部/底部 位置切换按钮
        _modeBtns = new Button[3];
        if (_isVideo) {
            int mx = 196;
            for (int i = 0; i < 3; i++) {
                int modeVal = _modeValues[i];
                var mb = new Button {
                    Text = _modeLabels[i],
                    Size = new Size(44, 22),
                    Location = new Point(mx + i * 48, 7),
                    FlatStyle = FlatStyle.Flat,
                    Font = new Font("Microsoft YaHei UI", 8.2f, FontStyle.Regular),
                    Cursor = Cursors.Hand,
                    TabStop = false,
                };
                mb.FlatAppearance.BorderSize = 1;
                mb.Click += (s, e) => { SelectedMode = modeVal; RefreshModeButtons(); _input.Focus(); };
                _modeBtns[i] = mb;
                this.Controls.Add(mb);
            }
            RefreshModeButtons();
        }

        // 右上角快捷色块 + 字数统计
        _colorDots = new Panel[_palette.Length];
        int dotStartX = barW - 76 - _palette.Length * 22;
        for (int i = 0; i < _palette.Length; i++) {
            int rgb = (_palette[i].R << 16) | (_palette[i].G << 8) | _palette[i].B;
            var dot = new Panel {
                Size = new Size(16, 16),
                Location = new Point(dotStartX + i * 22, 10),
                BackColor = _palette[i],
                Cursor = Cursors.Hand,
                Tag = rgb,
            };
            dot.Paint += (s, e) => {
                var p = (Panel)s;
                bool active = ((int)p.Tag == SelectedColor);
                using (var pen = new Pen(active ? Color.FromArgb(0, 161, 214) : Color.FromArgb(72, 76, 88), active ? 2f : 1f)) {
                    e.Graphics.DrawRectangle(pen, 0, 0, p.Width - 1, p.Height - 1);
                }
            };
            dot.Click += (s, e) => {
                SelectedColor = (int)((Panel)s).Tag;
                RefreshColorDots();
                _input.Focus();
            };
            _colorDots[i] = dot;
            this.Controls.Add(dot);
        }

        _counter = new Label {
            Text = "0/" + _maxLen,
            Size = new Size(60, 18),
            Location = new Point(barW - 72, 10),
            TextAlign = ContentAlignment.MiddleRight,
            ForeColor = Color.FromArgb(148, 154, 166),
            Font = new Font("Microsoft YaHei UI", 8.2f, FontStyle.Regular),
            BackColor = Color.Transparent,
        };
        this.Controls.Add(_counter);

        // 输入框外框（提供清晰的聚焦描边与内边距）
        int sendW = 84;
        int inputWrapW = barW - 14 - 14 - sendW - 10;
        var inputWrap = new Panel {
            Location = new Point(14, 38),
            Size = new Size(inputWrapW, 38),
            BackColor = Color.FromArgb(32, 35, 44),
        };
        inputWrap.Paint += (s, e) => {
            using (var pen = new Pen(Color.FromArgb(0, 161, 214), 1f)) {
                e.Graphics.DrawRectangle(pen, 0, 0, inputWrap.Width - 1, inputWrap.Height - 1);
            }
        };

        _input = new TextBox {
            BorderStyle = BorderStyle.None,
            BackColor = Color.FromArgb(32, 35, 44),
            ForeColor = Color.FromArgb(245, 247, 250),
            Font = new Font("Microsoft YaHei UI", 11f, FontStyle.Regular),
            Location = new Point(10, 9),
            Size = new Size(inputWrapW - 20, 22),
            MaxLength = _maxLen,
            Text = draft ?? "",
        };
        _input.TextChanged += (s, e) => UpdateCounter();
        _input.KeyDown += (s, e) => {
            if (e.KeyCode == Keys.Enter) {
                e.SuppressKeyPress = true;
                TrySubmit();
            } else if (e.KeyCode == Keys.Escape) {
                e.SuppressKeyPress = true;
                Submitted = false;
                this.Close();
            }
        };
        inputWrap.Controls.Add(_input);
        this.Controls.Add(inputWrap);

        _sendBtn = new Button {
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
        _sendBtn.Click += (s, e) => TrySubmit();
        this.Controls.Add(_sendBtn);

        // 定位到 mpv 窗口底部控制栏正上方居中
        Rectangle targetArea = Screen.PrimaryScreen.WorkingArea;
        if (ownerHwnd != 0) {
            DanmakuBarNative.RECT r;
            if (DanmakuBarNative.GetWindowRect((IntPtr)ownerHwnd, out r) && (r.Right - r.Left) > 200 && (r.Bottom - r.Top) > 160) {
                if (r.Right - r.Left < barW + 24) {
                    // 极窄窗口不越出屏幕
                    targetArea = Screen.FromRectangle(new Rectangle(r.Left, r.Top, r.Right - r.Left, r.Bottom - r.Top)).WorkingArea;
                }
                int x = r.Left + ((r.Right - r.Left) - barW) / 2;
                int y = r.Bottom - barH - 76;
                var scr = Screen.FromPoint(new Point(Math.Max(0, x), Math.Max(0, y))).WorkingArea;
                x = Math.Max(scr.Left + 8, Math.Min(x, scr.Right - barW - 8));
                y = Math.Max(scr.Top + 8, Math.Min(y, scr.Bottom - barH - 8));
                this.Location = new Point(x, y);
            } else {
                this.Location = new Point(targetArea.Left + (targetArea.Width - barW) / 2, targetArea.Bottom - barH - 90);
            }
        } else {
            this.Location = new Point(targetArea.Left + (targetArea.Width - barW) / 2, targetArea.Bottom - barH - 90);
        }

        UpdateCounter();

        this.Shown += (s, e) => {
            DanmakuBarNative.ApplyWin11Chrome(this.Handle);
            DanmakuBarNative.SetPlaceholder(_input, "发一条友善的弹幕见证当下（Enter 发送，Esc 取消）");
            DanmakuBarNative.SetForegroundWindow(this.Handle);
            this.Activate();
            _input.Focus();
            _input.SelectionStart = _input.Text.Length;
            _input.SelectionLength = 0;
        };
        this.Deactivate += (s, e) => {
            if (!Submitted) {
                this.Close();
            }
        };
    }

    protected override void OnPaint(PaintEventArgs e) {
        base.OnPaint(e);
        using (var pen = new Pen(Color.FromArgb(62, 66, 78), 1f)) {
            e.Graphics.DrawRectangle(pen, 0, 0, this.Width - 1, this.Height - 1);
        }
    }

    private void RefreshModeButtons() {
        for (int i = 0; i < _modeBtns.Length; i++) {
            if (_modeBtns[i] == null) continue;
            bool active = (_modeValues[i] == SelectedMode);
            _modeBtns[i].BackColor = active ? Color.FromArgb(0, 161, 214) : Color.FromArgb(34, 38, 48);
            _modeBtns[i].ForeColor = active ? Color.White : Color.FromArgb(186, 192, 204);
            _modeBtns[i].FlatAppearance.BorderColor = active ? Color.FromArgb(0, 161, 214) : Color.FromArgb(62, 66, 78);
        }
    }

    private void RefreshColorDots() {
        foreach (var dot in _colorDots) {
            if (dot != null) dot.Invalidate();
        }
    }

    private void UpdateCounter() {
        int len = _input.Text.Length;
        _counter.Text = len + "/" + _maxLen;
        _counter.ForeColor = (len >= _maxLen - 4) ? Color.FromArgb(255, 190, 85) : Color.FromArgb(148, 154, 166);
    }

    private void TrySubmit() {
        if (string.IsNullOrWhiteSpace(_input.Text)) {
            _input.Focus();
            return;
        }
        Submitted = true;
        this.Close();
    }
}
'@

Add-Type -TypeDefinition $cs -ReferencedAssemblies @('System.Windows.Forms', 'System.Drawing')

$form = New-Object DanmakuBarForm($headerText, $draftText, $isVideo, $maxLen, $Color, $DanmakuMode, $OwnerHwnd)
[void]$form.ShowDialog()

$payload = @{
    submitted = [bool]$form.Submitted
    text      = [string]$form.InputText
    color     = [int]$form.SelectedColor
    mode      = [int]$form.SelectedMode
} | ConvertTo-Json -Compress

$b64Out = [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($payload))
[Console]::Out.Write($b64Out)
