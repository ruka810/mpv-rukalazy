param(
    [string]$TitleB64 = '',
    [string]$SubtitleB64 = '',
    [string]$InitialB64 = '',
    [string]$HintB64 = '',
    [string]$OwnerHwnd = '0'
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
try { [System.IO.Directory]::SetCurrentDirectory($PSScriptRoot) } catch {}

function Decode-B64([string]$Value) {
    if ([string]::IsNullOrEmpty($Value)) { return '' }
    try { return [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Value)) }
    catch { return '' }
}

$titleText = Decode-B64 $TitleB64
$subtitleText = Decode-B64 $SubtitleB64
$initialText = Decode-B64 $InitialB64
$hintText = Decode-B64 $HintB64
if ([string]::IsNullOrWhiteSpace($titleText)) { $titleText = '输入内容' }
if ([string]::IsNullOrWhiteSpace($hintText)) { $hintText = '按 Enter 保存，清空内容可删除备注，Esc 取消' }

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -ReferencedAssemblies 'System.Windows.Forms', 'System.Drawing' -TypeDefinition @'
using System;
using System.Drawing;
using System.Runtime.InteropServices;
using System.Windows.Forms;

public sealed class DarkInputDialog : Form
{
    private const int DWMWA_WINDOW_CORNER_PREFERENCE = 33;
    private const int DWMWCP_ROUND = 2;
    private const int DWMWA_BORDER_COLOR = 34;
    private const uint GA_ROOT = 2;

    [StructLayout(LayoutKind.Sequential)]
    private struct RECT { public int Left; public int Top; public int Right; public int Bottom; }

    [DllImport("dwmapi.dll")]
    private static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int attrValue, int attrSize);

    [DllImport("user32.dll")]
    private static extern bool GetWindowRect(IntPtr hwnd, out RECT rect);

    [DllImport("user32.dll")]
    private static extern IntPtr GetAncestor(IntPtr hwnd, uint flags);

    [DllImport("user32.dll")]
    private static extern bool SetProcessDPIAware();

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool SetProcessDpiAwarenessContext(IntPtr value);

    private readonly Pen formBorderPen = new Pen(Color.FromArgb(78, 78, 92), 1f);
    private readonly TextBox inputBox;
    public string ResultText { get; private set; }
    public bool Accepted { get; private set; }

    public DarkInputDialog(string title, string subtitle, string initial, string hint, IntPtr ownerHwnd)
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

        var titleLabel = new Label();
        titleLabel.Text = title;
        titleLabel.Font = new Font("Microsoft YaHei UI", 11f, FontStyle.Bold, GraphicsUnit.Point);
        titleLabel.ForeColor = Color.FromArgb(245, 245, 250);
        titleLabel.BackColor = BackColor;
        titleLabel.AutoSize = false;
        titleLabel.Location = new Point(pad, y);
        titleLabel.Size = new Size(width - pad * 2, 24);
        Controls.Add(titleLabel);
        y += 26;

        if (hasSubtitle)
        {
            var subLabel = new Label();
            subLabel.Text = subtitle;
            subLabel.Font = new Font("Microsoft YaHei UI", 8.8f, FontStyle.Regular, GraphicsUnit.Point);
            subLabel.ForeColor = Color.FromArgb(156, 158, 170);
            subLabel.BackColor = BackColor;
            subLabel.AutoSize = false;
            subLabel.AutoEllipsis = true;
            subLabel.Location = new Point(pad, y);
            subLabel.Size = new Size(width - pad * 2, 20);
            Controls.Add(subLabel);
            y += 24;
        }
        else
        {
            y += 4;
        }

        var boxWrap = new Panel();
        boxWrap.BackColor = Color.FromArgb(38, 38, 46);
        boxWrap.Location = new Point(pad, y);
        boxWrap.Size = new Size(width - pad * 2, 34);
        boxWrap.Paint += delegate(object s, PaintEventArgs e)
        {
            using (var p = new Pen(Color.FromArgb(124, 114, 186), 1.5f))
                e.Graphics.DrawRectangle(p, 0, 0, boxWrap.Width - 1, boxWrap.Height - 1);
        };
        Controls.Add(boxWrap);

        inputBox = new TextBox();
        inputBox.BorderStyle = BorderStyle.None;
        inputBox.BackColor = Color.FromArgb(38, 38, 46);
        inputBox.ForeColor = Color.FromArgb(246, 246, 250);
        inputBox.Font = new Font("Microsoft YaHei UI", 10.5f, FontStyle.Regular, GraphicsUnit.Point);
        inputBox.Location = new Point(10, 7);
        inputBox.Size = new Size(boxWrap.Width - 20, 22);
        inputBox.Text = initial ?? String.Empty;
        inputBox.ImeMode = ImeMode.On;
        boxWrap.Controls.Add(inputBox);
        y += 42;

        var hintLabel = new Label();
        hintLabel.Text = hint;
        hintLabel.Font = new Font("Microsoft YaHei UI", 8.5f, FontStyle.Regular, GraphicsUnit.Point);
        hintLabel.ForeColor = Color.FromArgb(142, 144, 156);
        hintLabel.BackColor = BackColor;
        hintLabel.AutoSize = false;
        hintLabel.Location = new Point(pad, y);
        hintLabel.Size = new Size(width - pad * 2 - 156, 28);
        hintLabel.TextAlign = ContentAlignment.MiddleLeft;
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
            Activate();
            inputBox.Focus();
            inputBox.SelectionStart = 0;
            inputBox.SelectionLength = inputBox.Text.Length;
        };

        PositionNearOwner(ownerHwnd);
    }

    private Button CreateActionButton(string text, bool primary)
    {
        var btn = new Button();
        btn.Text = text;
        btn.FlatStyle = FlatStyle.Flat;
        btn.FlatAppearance.BorderSize = 1;
        btn.FlatAppearance.BorderColor = primary ? Color.FromArgb(146, 132, 224) : Color.FromArgb(72, 72, 84);
        btn.BackColor = primary ? Color.FromArgb(110, 96, 190) : Color.FromArgb(42, 42, 50);
        btn.ForeColor = Color.FromArgb(246, 246, 250);
        btn.Font = new Font("Microsoft YaHei UI", 9f, FontStyle.Regular, GraphicsUnit.Point);
        btn.Size = new Size(70, 28);
        btn.Cursor = Cursors.Hand;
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

        if (rawOwner != IntPtr.Zero)
        {
            IntPtr root = GetAncestor(rawOwner, GA_ROOT);
            if (root == IntPtr.Zero) root = rawOwner;
            RECT r;
            if (GetWindowRect(root, out r) && (r.Right - r.Left) > 100 && (r.Bottom - r.Top) > 100)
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
        try
        {
            int pref = DWMWCP_ROUND;
            DwmSetWindowAttribute(Handle, DWMWA_WINDOW_CORNER_PREFERENCE, ref pref, sizeof(int));
            int borderColor = 0x005C4E4E;
            DwmSetWindowAttribute(Handle, DWMWA_BORDER_COLOR, ref borderColor, sizeof(int));
        }
        catch { }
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

    public static DarkInputDialog RunDialog(string title, string subtitle, string initial, string hint, long ownerRaw)
    {
        try { SetProcessDpiAwarenessContext(new IntPtr(-4)); }
        catch { try { SetProcessDPIAware(); } catch { } }
        Application.EnableVisualStyles();
        var dlg = new DarkInputDialog(title, subtitle, initial, hint, new IntPtr(ownerRaw));
        dlg.ShowDialog();
        return dlg;
    }
}
'@

[long]$ownerVal = 0
[void][long]::TryParse($OwnerHwnd, [ref]$ownerVal)
$dlg = [DarkInputDialog]::RunDialog($titleText, $subtitleText, $initialText, $hintText, $ownerVal)
if ($dlg.Accepted) {
    $b64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($dlg.ResultText))
    [Console]::Out.Write("OK:" + $b64)
    exit 0
}
exit 1
