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

public sealed class UoscTooltipForm : Form
{
    private const int WM_MOUSEACTIVATE = 0x0021;
    private const int WM_NCHITTEST = 0x0084;
    private const int MA_NOACTIVATE = 3;
    private const int HTTRANSPARENT = -1;
    private const int WS_EX_NOACTIVATE = 0x08000000;
    private const int WS_EX_TOOLWINDOW = 0x00000080;
    private const int DWMWA_WINDOW_CORNER_PREFERENCE = 33;
    private const int DWMWCP_ROUNDSMALL = 3;
    private const int DWMWA_BORDER_COLOR = 34;

    [DllImport("dwmapi.dll")]
    private static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int attrValue, int attrSize);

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
        try
        {
            int pref = DWMWCP_ROUNDSMALL;
            DwmSetWindowAttribute(Handle, DWMWA_WINDOW_CORNER_PREFERENCE, ref pref, sizeof(int));
            int borderColor = 0x00524848; // COLORREF BGR for subtle #484852 border
            DwmSetWindowAttribute(Handle, DWMWA_BORDER_COLOR, ref borderColor, sizeof(int));
        }
        catch { }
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

public sealed class UoscWindowOwner : IWin32Window
{
    public IntPtr Handle { get; private set; }
    public UoscWindowOwner(IntPtr handle) { Handle = handle; }
}

public static class UoscNativeTooltip
{
    [StructLayout(LayoutKind.Sequential)]
    private struct RECT { public int Left; public int Top; public int Right; public int Bottom; }

    [StructLayout(LayoutKind.Sequential)]
    private struct POINT { public int X; public int Y; }

    [DllImport("user32.dll")]
    private static extern bool GetClientRect(IntPtr hwnd, out RECT rect);

    [DllImport("user32.dll")]
    private static extern bool ClientToScreen(IntPtr hwnd, ref POINT point);

    [DllImport("user32.dll")]
    private static extern bool IsIconic(IntPtr hwnd);

    [DllImport("user32.dll")]
    private static extern IntPtr GetAncestor(IntPtr hwnd, uint flags);

    [DllImport("user32.dll")]
    private static extern bool SetProcessDPIAware();

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool SetProcessDpiAwarenessContext(IntPtr value);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool SetWindowPos(IntPtr hwnd, IntPtr insertAfter, int x, int y, int cx, int cy, uint flags);

    private const uint SWP_NOSIZE = 0x0001;
    private const uint SWP_NOACTIVATE = 0x0010;
    private const uint SWP_SHOWWINDOW = 0x0040;
    private const uint GA_ROOT = 2;

    public static void Run(string pipeName, int ownerPid)
    {
        EnableDpiAwareness();
        Application.EnableVisualStyles();
        var form = new UoscTooltipForm();
        IntPtr unusedHandle = form.Handle;

        var context = new ApplicationContext();
        form.FormClosed += delegate { context.ExitThread(); };
        Process ownerProcess = WatchOwnerExit(ownerPid, form);
        Task.Factory.StartNew(delegate { Serve(pipeName, form); }, TaskCreationOptions.LongRunning);
        Application.Run(context);
        if (ownerProcess != null) ownerProcess.Dispose();
    }

    private static void EnableDpiAwareness()
    {
        try { SetProcessDpiAwarenessContext(new IntPtr(-4)); }
        catch { try { SetProcessDPIAware(); } catch { } }
    }

    private static Process WatchOwnerExit(int ownerPid, UoscTooltipForm form)
    {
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
            return owner;
        }
        catch { return null; }
    }

    private static IntPtr GetRootWindow(IntPtr hwnd)
    {
        if (hwnd == IntPtr.Zero) return IntPtr.Zero;
        IntPtr root = GetAncestor(hwnd, GA_ROOT);
        return root == IntPtr.Zero ? hwnd : root;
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
        if (command != "show") return;

        long rawHandle;
        if (!Int64.TryParse(StringValue(data, "window_id"), out rawHandle))
        {
            form.Hide();
            return;
        }
        IntPtr renderHwnd = new IntPtr(rawHandle);
        IntPtr ownerHwnd = GetRootWindow(renderHwnd);
        RECT client;
        POINT origin = new POINT();
        if (renderHwnd == IntPtr.Zero || ownerHwnd == IntPtr.Zero || IsIconic(ownerHwnd) ||
            !GetClientRect(renderHwnd, out client) || !ClientToScreen(renderHwnd, ref origin))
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

        Rectangle screen = Screen.FromPoint(new Point(right, top)).WorkingArea;
        float pointSize = Math.Max(9.0f, Math.Min(13.5f, NumberValue(data, "font_size") * scale * 0.62f));
        form.SetTextFont(pointSize);

        int padX = Math.Max(10, (int)Math.Round(12 * scale));
        int padY = Math.Max(6, (int)Math.Round(7 * scale));
        int gap = Math.Max(6, (int)Math.Round(6 * scale));
        int maxWidth = Math.Min(420, Math.Max(220, screen.Width / 3));

        TextFormatFlags textFlags = TextFormatFlags.WordBreak | TextFormatFlags.NoPadding | TextFormatFlags.TextBoxControl;
        Size measured = TextRenderer.MeasureText(text, form.TextLabel.Font,
            new Size(maxWidth - padX * 2, Int32.MaxValue), textFlags);
        int width = Math.Min(maxWidth, Math.Max(80, measured.Width + padX * 2));
        Size wrapped = TextRenderer.MeasureText(text, form.TextLabel.Font,
            new Size(width - padX * 2, Int32.MaxValue), textFlags);
        int height = Math.Max((int)Math.Round(26 * scale), wrapped.Height + padY * 2);

        // 优先放当前菜单右侧；右侧不够则放整个菜单栈最左侧（绝不遮挡父菜单）；再不够放菜单下方/上方。
        int x;
        int y = top + (itemHeight - height) / 2;
        if (right + gap + width <= screen.Right - 4)
        {
            x = right + gap;
        }
        else if (stackLeft - gap - width >= screen.Left + 4)
        {
            x = stackLeft - gap - width;
        }
        else
        {
            x = Math.Max(screen.Left + 4, Math.Min(left, screen.Right - width - 4));
            if (stackBottom + gap + height <= screen.Bottom - 4)
            {
                y = stackBottom + gap;
            }
            else if (stackTop - gap - height >= screen.Top + 4)
            {
                y = stackTop - gap - height;
            }
        }
        x = Math.Max(screen.Left + 4, Math.Min(x, screen.Right - width - 4));
        y = Math.Max(screen.Top + 4, Math.Min(y, screen.Bottom - height - 4));

        form.Size = new Size(width, height);
        form.TextLabel.Location = new Point(padX, padY);
        form.TextLabel.Size = new Size(width - padX * 2, height - padY * 2);
        form.TextLabel.Text = text;
        if (!form.Visible) form.Show(new UoscWindowOwner(ownerHwnd));
        SetWindowPos(form.Handle, IntPtr.Zero, x, y, 0, 0, SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW);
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
}
'@

[UoscNativeTooltip]::Run($PipeName, $OwnerPid)
