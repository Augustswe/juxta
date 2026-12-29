using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Drawing.Text;
using System.Runtime.InteropServices;
using Windows.Win32;
using Windows.Win32.Foundation;
using Windows.Win32.Graphics.Dwm;
using Windows.Win32.Graphics.Gdi;
using Windows.Win32.Storage.Xps;
using Windows.Win32.UI.WindowsAndMessaging;

namespace Tietu;

enum PickerMode
{
    Screenshot,
    Record,
}

enum PickerResultKind
{
    Region,
    Window,
}

sealed class PickerOutcome
{
    public PickerResultKind Kind;
    public Bitmap Image = null!;
    public Rectangle Bounds;
    public Rectangle? CropBounds;
    public string Title = "";
    public HWND Window;
}

/// <summary>截图/录屏选择器：鼠标移到窗口上高亮，单击截取或录制该窗口，拖动框选区域，Esc 或右键取消。</summary>
sealed class ScreenshotPicker
{
    const uint WmKeyDown = 0x0100;
    const uint WmKeyUp = 0x0101;
    const uint WmSysKeyDown = 0x0104;
    const uint WmSysKeyUp = 0x0105;
    const uint WmMouseMove = 0x0200;
    const uint WmLButtonDown = 0x0201;
    const uint WmLButtonUp = 0x0202;
    const uint WmRButtonUp = 0x0205;
    const uint WmDestroy = 0x0002;
    const uint WmSetCursor = 0x0020;

    const int VkMenu = 0x12;
    const int VkEscape = 0x1B;

    [DllImport("user32.dll")]
    static extern uint GetDpiForWindow(nint hwnd);

    sealed class WindowTarget
    {
        public HWND Handle;
        public Rectangle Bounds;
        public Rectangle ParentBounds;
        public string Title = "";
        public string? RegionTitle;
        public bool IsOurs;
        public bool IsSubRegion => RegionTitle != null;
    }

    public HWND Handle { get; }
    public static ScreenshotPicker? Current;

    readonly PickerMode mode;
    readonly Action<PickerOutcome?> onDone;
    readonly Rectangle virtualScreen;
    readonly Bitmap snapshot;
    readonly List<WindowTarget> targets = new();
    readonly WNDENUMPROC enumProc;

    WindowTarget? hovered;
    bool dragging;
    Point dragStart;
    Point dragCurrent;
    Point mouseScreen;
    bool closed;
    bool cleaned;
    HCURSOR crossCursor;

    public ScreenshotPicker(PickerMode mode, Action<PickerOutcome?> onDone, bool includeSubRegions = false)
    {
        this.mode = mode;
        this.onDone = onDone;
        virtualScreen = new Rectangle(
            PInvoke.GetSystemMetrics(SYSTEM_METRICS_INDEX.SM_XVIRTUALSCREEN),
            PInvoke.GetSystemMetrics(SYSTEM_METRICS_INDEX.SM_YVIRTUALSCREEN),
            PInvoke.GetSystemMetrics(SYSTEM_METRICS_INDEX.SM_CXVIRTUALSCREEN),
            PInvoke.GetSystemMetrics(SYSTEM_METRICS_INDEX.SM_CYVIRTUALSCREEN));
        snapshot = new Bitmap(virtualScreen.Width, virtualScreen.Height, PixelFormat.Format32bppArgb);
        using (var g = Graphics.FromImage(snapshot))
        {
            g.CopyFromScreen(
                virtualScreen.X, virtualScreen.Y, 0, 0, virtualScreen.Size, CopyPixelOperation.SourceCopy);
        }

        enumProc = EnumWindowCallback;
        PInvoke.EnumWindows(enumProc, 0);
        GC.KeepAlive(enumProc);

        if (mode == PickerMode.Screenshot && includeSubRegions)
        {
            EnrichVisualTargets();
        }

        PInvoke.GetCursorPos(out var cursor);
        mouseScreen = new Point(cursor.X, cursor.Y);
        hovered = TargetAt(mouseScreen);

        Handle = Program.CreateRawWindow(
            WINDOW_EX_STYLE.WS_EX_LAYERED | WINDOW_EX_STYLE.WS_EX_TOPMOST | WINDOW_EX_STYLE.WS_EX_TOOLWINDOW,
            "TietuWindow",
            mode == PickerMode.Record ? "选择录制范围" : "截图",
            WINDOW_STYLE.WS_POPUP,
            virtualScreen.X, virtualScreen.Y, virtualScreen.Width, virtualScreen.Height,
            HWND.Null);
        Current = this;
        Program.Picker = this;

        unsafe
        {
            crossCursor = PInvoke.LoadCursor(default, (char*)32515);
        }

        PInvoke.ShowWindow(Handle, SHOW_WINDOW_CMD.SW_SHOW);
        PInvoke.SetForegroundWindow(Handle);
        PInvoke.SetFocus(Handle);
        Render();
    }

    unsafe BOOL EnumWindowCallback(HWND hwnd, LPARAM lParam)
    {
        if (hwnd.IsNull || hwnd == Handle || hwnd == Program.MessageWindow) return true;
        if (ScreenshotEditor.Current is { } ed && hwnd == ed.Handle) return true;
        if (!PInvoke.IsWindowVisible(hwnd) || PInvoke.IsIconic(hwnd)) return true;

        uint pid = 0;
        PInvoke.GetWindowThreadProcessId(hwnd, &pid);
        bool isOurs = pid == Environment.ProcessId;

        long exStyle = PInvoke.GetWindowLongPtr(hwnd, WINDOW_LONG_PTR_INDEX.GWL_EXSTYLE);
        const long wsExToolWindow = 0x00000080L;
        const long wsExNoActivate = 0x08000000L;
        if ((exStyle & wsExNoActivate) != 0 && !isOurs) return true;

        Span<char> classBuf = stackalloc char[128];
        int classLen = PInvoke.GetClassName(hwnd, classBuf);
        string className = classLen > 0 ? new string(classBuf[..classLen]) : "";
        if (className is "Progman" or "WorkerW" or "Shell_TrayWnd" or "Shell_SecondaryTrayWnd"
            or "Windows.UI.Core.CoreWindow" or "ApplicationManager_DesktopShellWindow" or "DV2ControlHost"
            or "NarratorHelperWindow" or "ForegroundStaging")
        {
            return true;
        }

        int cloaked = 0;
        var cloakResult = PInvoke.DwmGetWindowAttribute(hwnd, (DWMWINDOWATTRIBUTE)14, &cloaked, 4);
        if ((int)cloakResult >= 0 && cloaked != 0) return true;

        PInvoke.GetWindowRect(hwnd, out var raw);
        var bounds = Rectangle.FromLTRB(raw.left, raw.top, raw.right, raw.bottom);
        RECT ext;
        var extResult = PInvoke.DwmGetWindowAttribute(hwnd, (DWMWINDOWATTRIBUTE)9, &ext, (uint)sizeof(RECT));
        if ((int)extResult >= 0 && ext.right > ext.left && ext.bottom > ext.top)
            bounds = Rectangle.FromLTRB(ext.left, ext.top, ext.right, ext.bottom);
        if (bounds.Width < 24 || bounds.Height < 24) return true;
        if (!bounds.IntersectsWith(virtualScreen)) return true;

        Span<char> titleBuf = stackalloc char[256];
        int titleLen = PInvoke.GetWindowText(hwnd, titleBuf);
        string title = titleLen > 0 ? new string(titleBuf[..titleLen]).Trim() : "";
        if (isOurs && title.Length == 0) return true;
        if ((exStyle & wsExToolWindow) != 0 && title.Length == 0 && !isOurs) return true;
        if (title.Length == 0) title = className.Length > 0 ? className : "窗口";

        targets.Add(new WindowTarget
        {
            Handle = hwnd,
            Bounds = bounds,
            ParentBounds = bounds,
            Title = title,
            IsOurs = isOurs,
        });
        return true;
    }

    static bool AltHeld => (PInvoke.GetKeyState(VkMenu) & 0x8000) != 0;

    void EnrichVisualTargets()
    {
        if (targets.Count == 0) return;
        var enriched = new List<WindowTarget>(targets.Count * 2);
        var frontFrames = new List<Rectangle>();
        int analyzed = 0;

        foreach (var win in targets)
        {
            var visible = Rectangle.Intersect(win.Bounds, virtualScreen);
            if (!win.IsOurs && analyzed < 8 && visible.Width > 0 && visible.Height > 0)
            {
                float scale = 1f;
                unsafe
                {
                    try
                    {
                        uint dpi = GetDpiForWindow((nint)win.Handle.Value);
                        if (dpi >= 96) scale = dpi / 96f;
                    }
                    catch
                    {
                    }
                }
                bool occludedMostly = frontFrames.Any(front =>
                {
                    var inter = Rectangle.Intersect(front, visible);
                    return inter.Width > 0 && inter.Height > 0
                        && (long)inter.Width * inter.Height >= (long)visible.Width * visible.Height * 9 / 10;
                });
                if (!occludedMostly && visible.Width >= 240 * scale && visible.Height >= 160 * scale)
                {
                    analyzed++;
                    var regions = VisualRegionDetector.Detect(snapshot, virtualScreen.Location, win.Bounds, scale);
                    foreach (var r in regions)
                    {
                        var center = new Point(r.Bounds.X + r.Bounds.Width / 2, r.Bounds.Y + r.Bounds.Height / 2);
                        if (frontFrames.Any(front => front.Contains(center))) continue;
                        enriched.Add(new WindowTarget
                        {
                            Handle = win.Handle,
                            Bounds = r.Bounds,
                            ParentBounds = win.Bounds,
                            Title = win.Title,
                            RegionTitle = r.Title,
                            IsOurs = win.IsOurs,
                        });
                    }
                }
            }
            enriched.Add(win);
            frontFrames.Add(win.Bounds);
        }

        targets.Clear();
        targets.AddRange(enriched);
    }

    WindowTarget? TargetAt(Point screenPoint)
    {
        foreach (var target in targets)
        {
            if (target.Bounds.Contains(screenPoint))
                return target;
        }
        return null;
    }

    public LRESULT HandleMessage(uint msg, WPARAM wParam, LPARAM lParam)
    {
        switch (msg)
        {
            case WmMouseMove:
                mouseScreen = ClientToScreenPoint(ClientPoint(lParam));
                if (dragging)
                {
                    dragCurrent = mouseScreen;
                }
                else
                {
                    hovered = TargetAt(mouseScreen);
                }
                Render();
                return default;
            case WmLButtonDown:
                PInvoke.SetCapture(Handle);
                dragging = true;
                dragStart = dragCurrent = ClientToScreenPoint(ClientPoint(lParam));
                hovered = null;
                Render();
                return default;
            case WmLButtonUp:
                PInvoke.ReleaseCapture();
                if (!dragging) return default;
                dragging = false;
                var up = ClientToScreenPoint(ClientPoint(lParam));
                var rect = NormalizedRect(dragStart, up);
                if (rect.Width >= 4 && rect.Height >= 4)
                {
                    FinishRegion(rect);
                }
                else
                {
                    var target = TargetAt(up);
                    if (target != null) FinishWindow(target);
                    else Cancel();
                }
                return default;
            case WmRButtonUp:
                Cancel();
                return default;
            case WmKeyDown:
                if ((int)wParam.Value == VkEscape)
                {
                    Cancel();
                    return default;
                }
                if ((int)wParam.Value == VkMenu)
                {
                    Render();
                    return default;
                }
                break;
            case WmKeyUp:
            case WmSysKeyDown:
            case WmSysKeyUp:
                if ((int)wParam.Value == VkMenu)
                {
                    Render();
                    return default;
                }
                break;
            case WmSetCursor:
                if (!crossCursor.IsNull)
                {
                    PInvoke.SetCursor(crossCursor);
                    return new LRESULT(1);
                }
                break;
            case WmDestroy:
                Cleanup();
                return default;
        }
        return PInvoke.DefWindowProc(Handle, msg, wParam, lParam);
    }

    static PointF ClientPoint(LPARAM lParam)
    {
        int x = (short)(lParam.Value & 0xFFFF);
        int y = (short)((lParam.Value >> 16) & 0xFFFF);
        return new PointF(x, y);
    }

    Point ClientToScreenPoint(PointF client)
    {
        return new Point((int)MathF.Round(virtualScreen.X + client.X), (int)MathF.Round(virtualScreen.Y + client.Y));
    }

    static Rectangle NormalizedRect(Point a, Point b)
    {
        int left = Math.Min(a.X, b.X);
        int top = Math.Min(a.Y, b.Y);
        int right = Math.Max(a.X, b.X);
        int bottom = Math.Max(a.Y, b.Y);
        return Rectangle.FromLTRB(left, top, right, bottom);
    }

    Rectangle LocalRect(Rectangle screenRect)
    {
        return new Rectangle(
            screenRect.X - virtualScreen.X,
            screenRect.Y - virtualScreen.Y,
            screenRect.Width,
            screenRect.Height);
    }

    void Render()
    {
        if (closed || Handle.IsNull) return;
        using var bitmap = new Bitmap(virtualScreen.Width, virtualScreen.Height, PixelFormat.Format32bppArgb);
        using (var g = Graphics.FromImage(bitmap))
        {
            g.Clear(Color.Black);
            g.DrawImage(snapshot, 0, 0, virtualScreen.Width, virtualScreen.Height);
            using (var dim = new SolidBrush(Color.FromArgb(120, 0, 0, 0)))
                g.FillRectangle(dim, 0, 0, virtualScreen.Width, virtualScreen.Height);
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;

            if (dragging)
            {
                var sel = NormalizedRect(dragStart, dragCurrent);
                sel.Intersect(Rectangle.FromLTRB(
                    virtualScreen.Left, virtualScreen.Top,
                    virtualScreen.Right, virtualScreen.Bottom));
                if (sel.Width > 1 && sel.Height > 1)
                {
                    DrawCleanRegion(g, sel);
                    var local = LocalRect(sel);
                    using (var fill = new SolidBrush(Color.FromArgb(28, 0, 122, 255)))
                        g.FillRectangle(fill, local);
                    using (var pen = new Pen(Color.White, 1.5f))
                        g.DrawRectangle(pen, local.X, local.Y, local.Width, local.Height);
                    DrawSizeLabel(g, local, sel.Width, sel.Height);
                }
            }
            else if (hovered != null)
            {
                var rect = (AltHeld && hovered.IsSubRegion) ? hovered.ParentBounds : hovered.Bounds;
                rect.Intersect(Rectangle.FromLTRB(
                    virtualScreen.Left, virtualScreen.Top,
                    virtualScreen.Right, virtualScreen.Bottom));
                if (rect.Width > 1 && rect.Height > 1)
                {
                    DrawCleanRegion(g, rect);
                    var local = LocalRect(rect);
                    using (var fill = new SolidBrush(Color.FromArgb(40, 0, 122, 255)))
                        g.FillRectangle(fill, local);
                    using (var pen = new Pen(Color.FromArgb(0, 122, 255), 3))
                        g.DrawRectangle(pen, local.X + 1.5f, local.Y + 1.5f, local.Width - 3, local.Height - 3);
                }
            }

            DrawHint(g);
        }
        Layered.Show(Handle, bitmap, 1f);
    }

    void DrawCleanRegion(Graphics g, Rectangle screenRect)
    {
        var src = LocalRect(screenRect);
        src.Intersect(new Rectangle(0, 0, snapshot.Width, snapshot.Height));
        if (src.Width <= 0 || src.Height <= 0) return;
        var dest = new Rectangle(src.X, src.Y, src.Width, src.Height);
        g.DrawImage(snapshot, dest, src, GraphicsUnit.Pixel);
    }

    void DrawSizeLabel(Graphics g, Rectangle local, int width, int height)
    {
        using var font = new Font("Segoe UI", 13, FontStyle.Bold, GraphicsUnit.Pixel);
        string text = $"{width} × {height}";
        var size = g.MeasureString(text, font);
        float x = Math.Min(bitmapWidthSafe - size.Width - 10, local.X + 8);
        float y = local.Y - size.Height - 10 >= 4 ? local.Y - size.Height - 8 : local.Y + 8;
        var bg = new RectangleF(x - 6, y - 3, size.Width + 12, size.Height + 6);
        using var brush = new SolidBrush(Color.FromArgb(175, 0, 0, 0));
        using var textBrush = new SolidBrush(Color.White);
        g.FillRectangle(brush, bg);
        g.DrawString(text, font, textBrush, x, y);
    }

    int bitmapWidthSafe => virtualScreen.Width;

    void DrawHint(Graphics g)
    {
        string hint;
        if (dragging) hint = "拖动框选，Esc 取消";
        else if (hovered != null)
        {
            if (mode == PickerMode.Record)
            {
                hint = "单击录制这个窗口，拖动框选录制区域";
            }
            else if (hovered.IsSubRegion)
            {
                hint = AltHeld ? "单击截取整个窗口，拖动框选" : $"单击截取{hovered.RegionTitle}，拖动框选 · Alt 截整窗";
            }
            else
            {
                hint = "单击截取窗口，拖动框选区域";
            }
        }
        else
            hint = mode == PickerMode.Record ? "单击窗口或拖动框选录制范围，Esc 取消" : "单击窗口截取，拖动框选区域，Esc 取消";

        using var font = new Font("Microsoft YaHei UI", 12, FontStyle.Regular, GraphicsUnit.Pixel);
        var textSize = g.MeasureString(hint, font);
        var pill = new RectangleF(0, 0, textSize.Width + 16, textSize.Height + 8);
        float localX = mouseScreen.X - virtualScreen.X;
        float localY = mouseScreen.Y - virtualScreen.Y;
        float x = localX + 16;
        float y = localY + 18;
        if (x + pill.Width > virtualScreen.Width - 8) x = localX - pill.Width - 16;
        if (y + pill.Height > virtualScreen.Height - 8) y = localY - pill.Height - 18;
        x = Math.Max(8, Math.Min(x, virtualScreen.Width - pill.Width - 8));
        y = Math.Max(8, Math.Min(y, virtualScreen.Height - pill.Height - 8));
        var rect = new RectangleF(x, y, pill.Width, pill.Height);
        using var path = RoundedRect(rect, 6);
        using var bg = new SolidBrush(Color.FromArgb(190, 0, 0, 0));
        using var textBrush = new SolidBrush(Color.White);
        g.FillPath(bg, path);
        g.DrawString(hint, font, textBrush, x + 8, y + 4);
    }

    static GraphicsPath RoundedRect(RectangleF rect, float radius)
    {
        var path = new GraphicsPath();
        float d = radius * 2;
        path.AddArc(rect.X, rect.Y, d, d, 180, 90);
        path.AddArc(rect.Right - d, rect.Y, d, d, 270, 90);
        path.AddArc(rect.Right - d, rect.Bottom - d, d, d, 0, 90);
        path.AddArc(rect.X, rect.Bottom - d, d, d, 90, 90);
        path.CloseFigure();
        return path;
    }

    void FinishRegion(Rectangle screenRect)
    {
        screenRect.Intersect(Rectangle.FromLTRB(
            virtualScreen.Left, virtualScreen.Top,
            virtualScreen.Right, virtualScreen.Bottom));
        if (screenRect.Width < 1 || screenRect.Height < 1)
        {
            Cancel();
            return;
        }
        var local = LocalRect(screenRect);
        var crop = snapshot.Clone(local, PixelFormat.Format32bppArgb);
        var outcome = new PickerOutcome
        {
            Kind = PickerResultKind.Region,
            Image = crop,
            Bounds = screenRect,
            Title = mode == PickerMode.Record ? "录屏区域" : "截图",
        };
        Finish(outcome);
    }

    static Rectangle ContextBoundsAround(Rectangle hit, Rectangle container)
    {
        int padX = Math.Clamp((int)MathF.Round(hit.Width * 0.6f), 140, 260);
        int padY = Math.Clamp((int)MathF.Round(hit.Height * 0.6f), 120, 220);
        var expanded = Rectangle.Inflate(hit, padX, padY);
        expanded.Intersect(container);
        return (expanded.Width >= hit.Width && expanded.Height >= hit.Height) ? expanded : hit;
    }

    void FinishWindow(WindowTarget target)
    {
        if (target.IsSubRegion && !AltHeld)
        {
            var clipped = Rectangle.Intersect(target.Bounds, virtualScreen);
            if (clipped.Width >= 1 && clipped.Height >= 1)
            {
                var container = Rectangle.Intersect(target.ParentBounds, virtualScreen);
                if (container.Width < clipped.Width || container.Height < clipped.Height)
                    container = virtualScreen;
                var contextBounds = ContextBoundsAround(clipped, container);
                var local = LocalRect(contextBounds);
                var crop = snapshot.Clone(local, PixelFormat.Format32bppArgb);
                Finish(new PickerOutcome
                {
                    Kind = PickerResultKind.Window,
                    Image = crop,
                    Bounds = contextBounds,
                    CropBounds = clipped,
                    Title = string.IsNullOrWhiteSpace(target.Title)
                        ? target.RegionTitle!
                        : $"{target.Title} · {target.RegionTitle}",
                    Window = target.Handle,
                });
                return;
            }
        }
        var captureBounds = target.IsSubRegion ? target.ParentBounds : target.Bounds;
        var (image, trimmedBounds) = CaptureWindow(target.Handle, captureBounds);
        var outcome = new PickerOutcome
        {
            Kind = PickerResultKind.Window,
            Image = image,
            Bounds = trimmedBounds,
            Title = string.IsNullOrWhiteSpace(target.Title) ? "窗口截图" : target.Title,
            Window = target.Handle,
        };
        Finish(outcome);
    }

    (Bitmap Image, Rectangle Bounds) CaptureWindow(HWND hwnd, Rectangle bounds)
    {
        var image = new Bitmap(Math.Max(1, bounds.Width), Math.Max(1, bounds.Height), PixelFormat.Format32bppArgb);
        bool captured = false;
        try
        {
            using var g = Graphics.FromImage(image);
            IntPtr hdc = g.GetHdc();
            try
            {
                captured = PInvoke.PrintWindow(hwnd, new HDC(hdc), (PRINT_WINDOW_FLAGS)2);
            }
            finally
            {
                g.ReleaseHdc(hdc);
            }
            if (!captured || IsMostlyBlank(image))
            {
                var localBounds = LocalRect(bounds);
                var src = Rectangle.Intersect(localBounds, new Rectangle(0, 0, snapshot.Width, snapshot.Height));
                if (src.Width > 0 && src.Height > 0)
                {
                    var dest = new Rectangle(src.X - localBounds.X, src.Y - localBounds.Y, src.Width, src.Height);
                    g.DrawImage(snapshot, dest, src, GraphicsUnit.Pixel);
                    captured = true;
                }
                else
                {
                    g.CopyFromScreen(bounds.X, bounds.Y, 0, 0, bounds.Size, CopyPixelOperation.SourceCopy);
                    captured = true;
                }
            }
        }
        catch
        {
            captured = false;
        }
        if (!captured)
        {
            using var fallback = new Bitmap(Math.Max(1, bounds.Width), Math.Max(1, bounds.Height));
            using var g = Graphics.FromImage(fallback);
            g.CopyFromScreen(bounds.X, bounds.Y, 0, 0, bounds.Size, CopyPixelOperation.SourceCopy);
            return (fallback.Clone(new Rectangle(0, 0, fallback.Width, fallback.Height), PixelFormat.Format32bppArgb), bounds);
        }
        var trimmed = TrimTransparentBorder(image, bounds);
        if (trimmed.Image != image) image.Dispose();
        return trimmed;
    }

    static unsafe (Bitmap Image, Rectangle Bounds) TrimTransparentBorder(Bitmap bitmap, Rectangle bounds)
    {
        int w = bitmap.Width, h = bitmap.Height;
        if (w <= 2 || h <= 2) return (bitmap, bounds);
        var data = bitmap.LockBits(new Rectangle(0, 0, w, h), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        int minX = w, maxX = -1, minY = h, maxY = -1;
        try
        {
            var ptr = (byte*)data.Scan0;
            for (int y = 0; y < h; y++)
            {
                byte* row = ptr + y * data.Stride;
                for (int x = 0; x < w; x++)
                {
                    if (row[x * 4 + 3] > 0)
                    {
                        if (x < minX) minX = x;
                        if (x > maxX) maxX = x;
                        if (y < minY) minY = y;
                        if (y > maxY) maxY = y;
                    }
                }
            }
        }
        finally
        {
            bitmap.UnlockBits(data);
        }
        if (maxX < minX || maxY < minY) return (bitmap, bounds);
        if (minX == 0 && minY == 0 && maxX == w - 1 && maxY == h - 1) return (bitmap, bounds);
        var cropRect = new Rectangle(minX, minY, maxX - minX + 1, maxY - minY + 1);
        var cropped = bitmap.Clone(cropRect, PixelFormat.Format32bppArgb);
        var newBounds = new Rectangle(bounds.X + minX, bounds.Y + minY, cropRect.Width, cropRect.Height);
        return (cropped, newBounds);
    }

    static bool IsMostlyBlank(Bitmap bitmap)
    {
        try
        {
            int stepX = Math.Max(1, bitmap.Width / 12);
            int stepY = Math.Max(1, bitmap.Height / 12);
            for (int y = 0; y < bitmap.Height; y += stepY)
            {
                for (int x = 0; x < bitmap.Width; x += stepX)
                {
                    var c = bitmap.GetPixel(x, y);
                    if (c.A != 0) return false;
                }
            }
            return true;
        }
        catch
        {
            return false;
        }
    }

    void Finish(PickerOutcome? outcome)
    {
        if (closed) return;
        closed = true;
        Cleanup();
        if (!Handle.IsNull)
            PInvoke.DestroyWindow(Handle);
        onDone(outcome);
    }

    void Cancel() => Finish(null);

    void Cleanup()
    {
        if (cleaned) return;
        cleaned = true;
        if (Current == this) Current = null;
        if (Program.Picker == this) Program.Picker = null;
        snapshot.Dispose();
    }
}
