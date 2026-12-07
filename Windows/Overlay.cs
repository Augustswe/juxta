using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using Windows.Win32;
using Windows.Win32.Foundation;
using Windows.Win32.Graphics.Gdi;
using Windows.Win32.UI.WindowsAndMessaging;

namespace Tietu;

sealed class ShotOverlay
{
    public HWND Handle { get; }
    readonly Action<Bitmap> done;
    bool dragging;
    int x0;
    int y0;
    int x1;
    int y1;

    public ShotOverlay(HWND owner, Action<Bitmap> done)
    {
        this.done = done;
        var x = PInvoke.GetSystemMetrics(SYSTEM_METRICS_INDEX.SM_XVIRTUALSCREEN);
        var y = PInvoke.GetSystemMetrics(SYSTEM_METRICS_INDEX.SM_YVIRTUALSCREEN);
        var width = PInvoke.GetSystemMetrics(SYSTEM_METRICS_INDEX.SM_CXVIRTUALSCREEN);
        var height = PInvoke.GetSystemMetrics(SYSTEM_METRICS_INDEX.SM_CYVIRTUALSCREEN);
        Handle = Program.CreatePopup(
            WINDOW_EX_STYLE.WS_EX_TOPMOST | WINDOW_EX_STYLE.WS_EX_TOOLWINDOW | WINDOW_EX_STYLE.WS_EX_LAYERED,
            "框选", x, y, width, height, owner);
        PInvoke.SetLayeredWindowAttributes(Handle, default, 80, LAYERED_WINDOW_ATTRIBUTES_FLAGS.LWA_ALPHA);
        PInvoke.ShowWindow(Handle, SHOW_WINDOW_CMD.SW_SHOW);
        PInvoke.SetForegroundWindow(Handle);
        _ = owner;
    }

    public LRESULT HandleMessage(uint msg, WPARAM wParam, LPARAM lParam)
    {
        switch (msg)
        {
            case 0x0201:
                dragging = true;
                x0 = x1 = Low(lParam);
                y0 = y1 = High(lParam);
                PInvoke.SetCapture(Handle);
                return default;
            case 0x0200 when dragging:
                x1 = Low(lParam);
                y1 = High(lParam);
                PInvoke.InvalidateRect(Handle, (RECT?)null, true);
                return default;
            case 0x0202 when dragging:
                dragging = false;
                PInvoke.ReleaseCapture();
                Finish();
                return default;
            case 0x0100 when (int)wParam.Value == 0x1B:
                Close();
                return default;
            case 0x000F:
                Paint();
                return default;
        }
        return PInvoke.DefWindowProc(Handle, msg, wParam, lParam);
    }

    void Finish()
    {
        var left = Math.Min(x0, x1);
        var top = Math.Min(y0, y1);
        var width = Math.Abs(x1 - x0);
        var height = Math.Abs(y1 - y0);
        var origin = new Point(left, top);
        PInvoke.ClientToScreen(Handle, ref origin);
        PInvoke.ShowWindow(Handle, SHOW_WINDOW_CMD.SW_HIDE);
        Thread.Sleep(60);
        Close();
        if (width < 4 || height < 4) return;
        var bitmap = new Bitmap(width, height, PixelFormat.Format32bppArgb);
        using (var graphics = Graphics.FromImage(bitmap))
        {
            graphics.CopyFromScreen(origin.X, origin.Y, 0, 0, new Size(width, height), CopyPixelOperation.SourceCopy);
        }
        var folder = Environment.GetFolderPath(Environment.SpecialFolder.MyPictures);
        var path = Path.Combine(folder, "贴图工具");
        Directory.CreateDirectory(path);
        bitmap.Save(Path.Combine(path, $"截图 {DateTime.Now:yyyy-MM-dd HH-mm-ss}.png"), ImageFormat.Png);
        done(bitmap);
    }

    unsafe void Paint()
    {
        var paint = new PAINTSTRUCT();
        var dc = PInvoke.BeginPaint(Handle, &paint);
        var brush = PInvoke.CreateSolidBrush(new COLORREF(0x222222));
        PInvoke.GetClientRect(Handle, out var rect);
        var raw = rect;
        PInvoke.FillRect(dc, &raw, brush);
        if (dragging)
        {
            var band = new RECT
            {
                left = Math.Min(x0, x1),
                top = Math.Min(y0, y1),
                right = Math.Max(x0, x1),
                bottom = Math.Max(y0, y1),
            };
            var white = PInvoke.CreateSolidBrush(new COLORREF(0xFFFFFF));
            PInvoke.FrameRect(dc, &band, white);
            PInvoke.DeleteObject(white);
        }
        PInvoke.DeleteObject(brush);
        PInvoke.EndPaint(Handle, &paint);
    }

    void Close()
    {
        PInvoke.DestroyWindow(Handle);
        Program.OverlayClosed();
    }

    static int Low(LPARAM value) => (short)(value.Value & 0xFFFF);
    static int High(LPARAM value) => (short)((value.Value >> 16) & 0xFFFF);
}

sealed class Recorder
{
    readonly RECT screen;
    readonly AviWriter writer;
    readonly string path;

    public Recorder(RECT screen, string path)
    {
        this.screen = screen;
        this.path = path;
        var width = Math.Max(2, (screen.right - screen.left) & ~1);
        var height = Math.Max(2, (screen.bottom - screen.top) & ~1);
        writer = new AviWriter(path, width, height, 8);
    }

    public void Tick()
    {
        var width = screen.right - screen.left;
        var height = screen.bottom - screen.top;
        using var bitmap = new Bitmap(width, height, PixelFormat.Format24bppRgb);
        using (var graphics = Graphics.FromImage(bitmap))
        {
            graphics.CopyFromScreen(screen.left, screen.top, 0, 0, new Size(width, height), CopyPixelOperation.SourceCopy);
        }
        using var jpeg = new MemoryStream();
        bitmap.Save(jpeg, ImageFormat.Jpeg);
        writer.AddJpeg(jpeg.ToArray());
    }

    public void Stop()
    {
        writer.Dispose();
        try
        {
            Process.Start(new ProcessStartInfo("explorer.exe", "/select,\"" + path + "\"") { UseShellExecute = true });
        }
        catch (System.ComponentModel.Win32Exception)
        {
        }
    }
}
