using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Drawing.Text;
using System.Runtime.InteropServices;
using Windows.Win32;
using Windows.Win32.Foundation;
using Windows.Win32.Graphics.Gdi;
using Windows.Win32.UI.Controls.Dialogs;
using Windows.Win32.UI.WindowsAndMessaging;

namespace Tietu;

enum AnnotationKind
{
    Rectangle,
    Ellipse,
    Arrow,
    Pen,
    Text,
}

sealed class Annotation
{
    public AnnotationKind Kind;
    public Color Color = Color.Red;
    public float LineWidth = 4.5f;
    public PointF Start;
    public PointF End;
    public List<PointF> Points = new();
    public string Text = "";
    public float FontSize = 36;
    public bool Filled = true;

    public Annotation Clone()
    {
        return new Annotation
        {
            Kind = Kind,
            Color = Color,
            LineWidth = LineWidth,
            Start = Start,
            End = End,
            Points = new List<PointF>(Points),
            Text = Text,
            FontSize = FontSize,
            Filled = Filled,
        };
    }
}

/// <summary>截图完成后直接在原位置浮出图片和一条小工具栏，在图上标注、移动、缩放，确认后复制并更新最近一张。</summary>
sealed class ScreenshotEditor
{
    const uint WmDestroy = 0x0002;
    const uint WmKeyDown = 0x0100;
    const uint WmMouseMove = 0x0200;
    const uint WmLButtonDown = 0x0201;
    const uint WmLButtonUp = 0x0202;
    const uint WmMButtonDown = 0x0207;
    const uint WmMButtonUp = 0x0208;
    const uint WmMouseWheel = 0x020A;
    const uint WmMouseHWheel = 0x020E;
    const uint WmCommitEdit = 0x8001;
    const uint WmCancelEdit = 0x8002;
    const uint WmSetFont = 0x0030;

    const int VkReturn = 0x0D;
    const int VkEscape = 0x1B;
    const int VkDelete = 0x2E;
    const int VkBack = 0x08;
    const int VkControl = 0x11;
    const int VkShift = 0x10;
    const int VkOemPlus = 0xBB;
    const int VkAdd = 0x6B;
    const int VkOemMinus = 0xBD;
    const int VkSubtract = 0x6D;

    const float BarWidth = 696;
    const float BarHeight = 38;
    const float BarGap = 6;
    const float BarBottom = 28;
    const float TextFontView = 24;

    static readonly Color[] Palette =
    {
        Color.FromArgb(255, 59, 48),
        Color.FromArgb(255, 149, 0),
        Color.FromArgb(255, 204, 0),
        Color.FromArgb(52, 199, 89),
        Color.FromArgb(0, 122, 255),
        Color.FromArgb(175, 82, 222),
        Color.White,
        Color.Black,
    };

    static readonly string[] ToolIds = { "rectangle", "ellipse", "arrow", "pen", "text" };
    static readonly string[] ToolShortcuts = { "r", "o", "a", "p", "t" };

    static readonly Dictionary<HWND, ScreenshotEditor> editOwners = new();
    static readonly Dictionary<HWND, WNDPROC> editOriginals = new();
    static readonly WNDPROC EditProcDelegate = EditWndProc;
    static readonly uint[] customColors = new uint[16];

    public HWND Handle { get; }
    public static ScreenshotEditor? Current;

    readonly CaptureItem item;
    readonly bool fullScreen;
    readonly Bitmap source;
    readonly int panelW;
    readonly int panelH;
    readonly RectangleF canvasRect;
    readonly float barX;
    readonly float barY;
    readonly HWND previousForeground;

    int windowX;
    int windowY;
    float baseScale = 1;
    float displayScale = 1;
    PointF imageOrigin;
    readonly List<Annotation> annotations = new();
    readonly List<List<Annotation>> undoStack = new();
    Annotation? draft;
    AnnotationKind? tool;
    Color currentColor = Palette[0];
    float currentLineWidth = 4.5f;
    bool fillEnabled = true;
    int selectedIndex = -1;
    string hoverId = "";

    // mouse interaction state
    bool draggingSlider;
    bool draggingWindow;
    bool panning;
    Point windowDragCursor;
    Point windowDragOrigin;
    Point panStartCursor;
    PointF panStartOrigin;

    int moveIndex = -1;
    PointF moveStart;
    Annotation? moveOriginal;
    bool moveChanged;
    List<Annotation>? moveSnapshot;

    int resizeIndex = -1;
    ResizeHandle resizeHandle;
    Annotation? resizeOriginal;
    bool resizeChanged;
    List<Annotation>? resizeSnapshot;

    // inline text
    HWND activeEdit;
    PointF textAnchor;
    float textFontPx = 36;
    Color activeTextColor = Color.Red;
    int editingTextIndex = -1;
    int pendingTextEditIndex = -1;
    float currentTextViewSize = TextFontView;
    float activeTextFontViewSize = TextFontView;
    DateTime lastTextResizeAt = DateTime.MinValue;
    IDisposable? activeEditFont;

    ScreenshotEditor(CaptureItem item, bool fullScreen, Rectangle anchor)
    {
        this.item = item;
        this.fullScreen = fullScreen;
        source = item.Image;
        previousForeground = PInvoke.GetForegroundWindow();
        currentLineWidth = Math.Clamp(Program.Settings.EditorLineWidth, 1f, 24f);
        fillEnabled = Program.Settings.EditorFillEnabled;

        var screen = ScreenOf(RectangleToPoint(anchor));
        var work = screen.work;
        int imgW = source.Width;
        int imgH = source.Height;

        if (fullScreen)
        {
            panelW = screen.bounds.Width;
            panelH = screen.bounds.Height;
            canvasRect = new RectangleF(0, 0, panelW, panelH);
            windowX = screen.bounds.X;
            windowY = screen.bounds.Y;
            baseScale = Math.Min((float)panelW / imgW, (float)panelH / imgH);
            barX = (panelW - BarWidth) / 2f;
            barY = panelH - BarBottom - BarHeight;
        }
        else
        {
            float fit = Math.Min(1f, Math.Min((work.Width - 80f) / imgW, (work.Height - BarHeight - BarGap - 96f) / imgH));
            fit = Math.Max(0.05f, fit);
            float shownW = MathF.Round(imgW * fit);
            float shownH = MathF.Round(imgH * fit);
            panelW = (int)MathF.Max(shownW, BarWidth);
            panelH = (int)(shownH + BarGap + BarHeight);
            float canvasX = MathF.Round((panelW - shownW) / 2f);
            canvasRect = new RectangleF(canvasX, 0, shownW, shownH);
            float anchorCenterX = anchor.X + anchor.Width / 2f;
            float anchorCenterY = anchor.Y + anchor.Height / 2f;
            int desiredX = (int)MathF.Round(anchorCenterX - panelW / 2f);
            int desiredY = (int)MathF.Round(anchorCenterY - shownH / 2f);
            int maxX = Math.Max(work.X + 8, work.Right - panelW - 8);
            int maxY = Math.Max(work.Y + 8, work.Bottom - panelH - 8);
            windowX = Math.Clamp(desiredX, work.X + 8, maxX);
            windowY = Math.Clamp(desiredY, work.Y + 8, maxY);
            baseScale = fit;
            barX = (panelW - BarWidth) / 2f;
            barY = shownH + BarGap;
        }
        displayScale = baseScale;
        CenterImage();

        Handle = Program.CreateRawWindow(
            WINDOW_EX_STYLE.WS_EX_LAYERED | WINDOW_EX_STYLE.WS_EX_TOPMOST | WINDOW_EX_STYLE.WS_EX_TOOLWINDOW,
            "TietuWindow",
            "截图编辑",
            WINDOW_STYLE.WS_POPUP,
            windowX, windowY, panelW, panelH,
            HWND.Null);
        Current = this;
    }

    public static void Open(CaptureItem item, bool fullScreen, Rectangle anchor)
    {
        Program.CloseEditor();
        var editor = new ScreenshotEditor(item, fullScreen, anchor);
        Program.Editor = editor;
        PInvoke.ShowWindow(editor.Handle, SHOW_WINDOW_CMD.SW_SHOW);
        PInvoke.SetForegroundWindow(editor.Handle);
        PInvoke.SetFocus(editor.Handle);
        editor.Render();
    }

    static (Rectangle bounds, Rectangle work) ScreenOf(Point point)
    {
        var monitor = PInvoke.MonitorFromPoint(point, MONITOR_FROM_FLAGS.MONITOR_DEFAULTTONEAREST);
        var info = new MONITORINFO { cbSize = (uint)Marshal.SizeOf<MONITORINFO>() };
        if (!PInvoke.GetMonitorInfo(monitor, ref info))
        {
            var vs = new Rectangle(
                PInvoke.GetSystemMetrics(SYSTEM_METRICS_INDEX.SM_XVIRTUALSCREEN),
                PInvoke.GetSystemMetrics(SYSTEM_METRICS_INDEX.SM_YVIRTUALSCREEN),
                PInvoke.GetSystemMetrics(SYSTEM_METRICS_INDEX.SM_CXVIRTUALSCREEN),
                PInvoke.GetSystemMetrics(SYSTEM_METRICS_INDEX.SM_CYVIRTUALSCREEN));
            return (vs, vs);
        }
        return (
            Rectangle.FromLTRB(info.rcMonitor.left, info.rcMonitor.top, info.rcMonitor.right, info.rcMonitor.bottom),
            Rectangle.FromLTRB(info.rcWork.left, info.rcWork.top, info.rcWork.right, info.rcWork.bottom));
    }

    static Point RectangleToPoint(Rectangle r) => new(r.X + r.Width / 2, r.Y + r.Height / 2);

    static Rectangle VirtualScreen()
    {
        return new Rectangle(
            PInvoke.GetSystemMetrics(SYSTEM_METRICS_INDEX.SM_XVIRTUALSCREEN),
            PInvoke.GetSystemMetrics(SYSTEM_METRICS_INDEX.SM_YVIRTUALSCREEN),
            PInvoke.GetSystemMetrics(SYSTEM_METRICS_INDEX.SM_CXVIRTUALSCREEN),
            PInvoke.GetSystemMetrics(SYSTEM_METRICS_INDEX.SM_CYVIRTUALSCREEN));
    }

    public LRESULT HandleMessage(uint msg, WPARAM wParam, LPARAM lParam)
    {
        switch (msg)
        {
            case WmLButtonDown:
                OnLeftDown(ClientPoint(lParam));
                return default;
            case WmMouseMove:
                OnMouseMove(ClientPoint(lParam));
                return default;
            case WmLButtonUp:
                OnLeftUp(ClientPoint(lParam));
                return default;
            case WmMButtonDown:
                CommitText();
                panning = true;
                PInvoke.SetCapture(Handle);
                PInvoke.GetCursorPos(out var mc);
                panStartCursor = new Point(mc.X, mc.Y);
                panStartOrigin = imageOrigin;
                return default;
            case WmMButtonUp:
                panning = false;
                PInvoke.ReleaseCapture();
                return default;
            case WmMouseWheel:
                OnWheel(wParam, lParam, horizontal: false);
                return default;
            case WmMouseHWheel:
                OnWheel(wParam, lParam, horizontal: true);
                return default;
            case WmKeyDown:
                HandleKey((int)wParam.Value);
                return default;
            case WmCommitEdit:
                CommitText();
                return default;
            case WmCancelEdit:
                CancelText();
                return default;
            case WmDestroy:
                CancelText();
                if (Current == this) Current = null;
                if (Program.Editor == this) Program.Editor = null;
                var prev = previousForeground;
                if (!prev.IsNull && prev != Handle && PInvoke.IsWindow(prev) && PInvoke.IsWindowVisible(prev))
                {
                    unsafe
                    {
                        uint pid = 0;
                        PInvoke.GetWindowThreadProcessId(prev, &pid);
                        if (pid != Environment.ProcessId)
                        {
                            PInvoke.SetForegroundWindow(prev);
                        }
                    }
                }
                return default;
        }
        return PInvoke.DefWindowProc(Handle, msg, wParam, lParam);
    }

    // ---------- coordinate helpers ----------

    static PointF ClientPoint(LPARAM lParam)
    {
        int x = (short)(lParam.Value & 0xFFFF);
        int y = (short)((lParam.Value >> 16) & 0xFFFF);
        return new PointF(x, y);
    }

    static Point ScreenPoint(LPARAM lParam)
    {
        int x = (short)(lParam.Value & 0xFFFF);
        int y = (short)((lParam.Value >> 16) & 0xFFFF);
        return new Point(x, y);
    }

    PointF ToImage(PointF view)
    {
        float scale = Math.Max(0.0001f, displayScale);
        return new PointF((view.X - imageOrigin.X) / scale, (view.Y - imageOrigin.Y) / scale);
    }

    PointF ToView(PointF image)
    {
        return new PointF(imageOrigin.X + image.X * displayScale, imageOrigin.Y + image.Y * displayScale);
    }

    PointF ClampedImage(PointF point)
    {
        return new PointF(
            Math.Clamp(point.X, 0, source.Width),
            Math.Clamp(point.Y, 0, source.Height));
    }

    void CenterImage()
    {
        float w = source.Width * displayScale;
        float h = source.Height * displayScale;
        imageOrigin = new PointF(
            canvasRect.X + (canvasRect.Width - w) / 2f,
            canvasRect.Y + (canvasRect.Height - h) / 2f);
    }

    void ClampOrigin()
    {
        float w = source.Width * displayScale;
        float h = source.Height * displayScale;
        if (w <= canvasRect.Width)
            imageOrigin.X = canvasRect.X + (canvasRect.Width - w) / 2f;
        else
            imageOrigin.X = Math.Clamp(imageOrigin.X, canvasRect.Right - w, canvasRect.X);
        if (h <= canvasRect.Height)
            imageOrigin.Y = canvasRect.Y + (canvasRect.Height - h) / 2f;
        else
            imageOrigin.Y = Math.Clamp(imageOrigin.Y, canvasRect.Bottom - h, canvasRect.Y);
    }

    int ZoomPercent => (int)MathF.Round(displayScale / Math.Max(0.0001f, baseScale) * 100f);

    void ZoomBy(float factor, PointF anchor)
    {
        CommitText();
        float scale = Math.Max(0.0001f, displayScale);
        float next = Math.Clamp(scale * factor, baseScale * 0.2f, baseScale * 10f);
        float ix = (anchor.X - imageOrigin.X) / scale;
        float iy = (anchor.Y - imageOrigin.Y) / scale;
        displayScale = next;
        imageOrigin = new PointF(anchor.X - ix * next, anchor.Y - iy * next);
        ClampOrigin();
        Render();
    }

    void ResetZoom()
    {
        CommitText();
        displayScale = baseScale;
        CenterImage();
        Render();
    }

    float? AdjustTextSize(float factor)
    {
        if (!float.IsFinite(factor) || factor <= 0) return null;
        float scale = Math.Max(0.0001f, displayScale);
        if (activeEdit != default)
        {
            float currentView = activeTextFontViewSize > 0 ? activeTextFontViewSize : TextFontView;
            float nextView = Math.Clamp(currentView * factor, 10f, 240f);
            activeTextFontViewSize = nextView;
            textFontPx = nextView / scale;
            if (editingTextIndex < 0) currentTextViewSize = nextView;
            try
            {
                var replacement = PInvoke.CreateFont(
                    -(int)MathF.Round(nextView), 0, 0, 0, 600, 0, 0, 0, 1, 0, 0, 0, 0, "Microsoft YaHei UI");
                var previous = activeEditFont;
                activeEditFont = replacement;
                PInvoke.SendMessage(activeEdit, WmSetFont, new WPARAM((nuint)(nint)replacement.DangerousGetHandle()), 1);
                previous?.Dispose();
            }
            catch
            {
            }
            return nextView;
        }
        if (selectedIndex >= 0 && selectedIndex < annotations.Count && annotations[selectedIndex].Kind == AnnotationKind.Text)
        {
            var annotation = annotations[selectedIndex];
            float currentView = annotation.FontSize * scale;
            float nextView = Math.Clamp(currentView * factor, 10f, 240f);
            if ((DateTime.Now - lastTextResizeAt).TotalSeconds > 0.6)
            {
                undoStack.Add(CloneAnnotations(annotations));
                lastTextResizeAt = DateTime.Now;
            }
            annotations[selectedIndex].FontSize = nextView / scale;
            currentTextViewSize = nextView;
            Render();
            return nextView;
        }
        return null;
    }

    void PanBy(float dx, float dy)
    {
        imageOrigin = new PointF(imageOrigin.X + dx, imageOrigin.Y + dy);
        ClampOrigin();
        Render();
    }

    // ---------- drawing ----------

    void Render()
    {
        if (Handle.IsNull) return;
        using var bitmap = new Bitmap(panelW, panelH, PixelFormat.Format32bppArgb);
        using (var g = Graphics.FromImage(bitmap))
        {
            g.Clear(Color.Transparent);
            using (var hitArea = new SolidBrush(Color.FromArgb(1, 0, 0, 0)))
            {
                if (fullScreen) g.FillRectangle(hitArea, 0, 0, panelW, panelH);
                else g.FillRectangle(hitArea, canvasRect);
            }
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.InterpolationMode = InterpolationMode.HighQualityBicubic;
            g.PixelOffsetMode = PixelOffsetMode.Half;
            g.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;

            var state = g.Save();
            g.SetClip(canvasRect);
            g.DrawImage(
                source,
                new RectangleF(
                    imageOrigin.X, imageOrigin.Y,
                    source.Width * displayScale, source.Height * displayScale));
            for (int i = 0; i < annotations.Count; i++)
            {
                if (i == editingTextIndex) continue;
                DrawAnnotation(g, annotations[i], displayScale, imageOrigin);
            }
            if (draft != null)
            {
                DrawAnnotation(g, draft, displayScale, imageOrigin);
            }
            DrawImageBoundary(g, new RectangleF(
                imageOrigin.X,
                imageOrigin.Y,
                source.Width * displayScale,
                source.Height * displayScale));
            if (selectedIndex >= 0 && selectedIndex < annotations.Count)
            {
                DrawSelection(g, annotations[selectedIndex]);
            }
            g.Restore(state);
            DrawBar(g);
        }
        Layered.Show(Handle, bitmap, 1f);
    }

    static void DrawImageBoundary(Graphics g, RectangleF rect)
    {
        const float lineWidth = 1.25f;
        var inset = rect;
        inset.Inflate(-lineWidth / 2, -lineWidth / 2);
        if (inset.Width <= 1 || inset.Height <= 1) return;
        using var brush = new LinearGradientBrush(
            new RectangleF(rect.X - 1, rect.Y - 1, Math.Max(2, rect.Width + 2), Math.Max(2, rect.Height + 2)),
            Color.Cyan,
            Color.Magenta,
            35f);
        brush.InterpolationColors = new ColorBlend
        {
            Colors = new[]
            {
                Color.FromArgb(0, 199, 255),
                Color.FromArgb(122, 92, 255),
                Color.FromArgb(255, 69, 184),
                Color.FromArgb(255, 179, 51),
                Color.FromArgb(0, 199, 255),
            },
            Positions = new[] { 0f, 0.25f, 0.5f, 0.75f, 1f },
        };
        using var pen = new Pen(brush, lineWidth);
        g.DrawRectangle(pen, inset.X, inset.Y, inset.Width, inset.Height);
    }

    static GraphicsPath RoundRect(RectangleF rect, float radius)
    {
        var path = new GraphicsPath();
        float d = radius * 2;
        if (radius <= 0 || rect.Width <= d || rect.Height <= d)
        {
            path.AddRectangle(rect);
            return path;
        }
        path.AddArc(rect.X, rect.Y, d, d, 180, 90);
        path.AddArc(rect.Right - d, rect.Y, d, d, 270, 90);
        path.AddArc(rect.Right - d, rect.Bottom - d, d, d, 0, 90);
        path.AddArc(rect.X, rect.Bottom - d, d, d, 90, 90);
        path.CloseFigure();
        return path;
    }

    static Font UiFont(float size, FontStyle style = FontStyle.Regular)
    {
        return new Font("Microsoft YaHei UI", size, style, GraphicsUnit.Pixel);
    }

    static Font IconFont(float size)
    {
        return new Font("Segoe MDL2 Assets", size, FontStyle.Regular, GraphicsUnit.Pixel);
    }

    static Font TextFont(float size)
    {
        return new Font("Microsoft YaHei UI", size, FontStyle.Bold, GraphicsUnit.Pixel);
    }

    void DrawAnnotation(Graphics g, Annotation a, float scale, PointF offset)
    {
        PointF P(PointF p) => new(offset.X + p.X * scale, offset.Y + p.Y * scale);
        float lw = Math.Max(1f, a.LineWidth * scale);
        var color = a.Color;

        if (a.Kind == AnnotationKind.Rectangle || a.Kind == AnnotationKind.Ellipse)
        {
            PointF p1 = P(a.Start);
            PointF p2 = P(a.End);
            var rect = RectangleF.FromLTRB(Math.Min(p1.X, p2.X), Math.Min(p1.Y, p2.Y), Math.Max(p1.X, p2.X), Math.Max(p1.Y, p2.Y));
            using var pen = new Pen(color, lw);
            if (a.Filled)
            {
                using var fill = new SolidBrush(Color.FromArgb(41, color));
                if (a.Kind == AnnotationKind.Rectangle)
                {
                    g.FillRectangle(fill, rect);
                    g.DrawRectangle(pen, rect.X, rect.Y, rect.Width, rect.Height);
                }
                else
                {
                    g.FillEllipse(fill, rect);
                    g.DrawEllipse(pen, rect);
                }
            }
            else
            {
                if (a.Kind == AnnotationKind.Rectangle)
                    g.DrawRectangle(pen, rect.X, rect.Y, rect.Width, rect.Height);
                else
                    g.DrawEllipse(pen, rect);
            }
            return;
        }

        if (a.Kind == AnnotationKind.Arrow)
        {
            PointF start = P(a.Start);
            PointF end = P(a.End);
            float dx = end.X - start.X;
            float dy = end.Y - start.Y;
            if (MathF.Sqrt(dx * dx + dy * dy) <= 0.5f) return;
            using var pen = new Pen(color, lw) { StartCap = LineCap.Round, EndCap = LineCap.Round, LineJoin = LineJoin.Round };
            g.DrawLine(pen, start, end);
            float angle = MathF.Atan2(dy, dx);
            float head = Math.Max(lw * 3.4f, 11f);
            const float spread = 0.5f;
            g.DrawLine(pen, end, new PointF(end.X - head * MathF.Cos(angle - spread), end.Y - head * MathF.Sin(angle - spread)));
            g.DrawLine(pen, end, new PointF(end.X - head * MathF.Cos(angle + spread), end.Y - head * MathF.Sin(angle + spread)));
            return;
        }

        if (a.Kind == AnnotationKind.Pen)
        {
            if (a.Points.Count == 0) return;
            using var pen = new Pen(color, lw) { StartCap = LineCap.Round, EndCap = LineCap.Round, LineJoin = LineJoin.Round };
            if (a.Points.Count == 1)
            {
                PointF p = P(a.Points[0]);
                using var brush = new SolidBrush(color);
                g.FillEllipse(brush, p.X - lw / 2, p.Y - lw / 2, lw, lw);
                return;
            }
            var pts = new PointF[a.Points.Count];
            for (int i = 0; i < a.Points.Count; i++) pts[i] = P(a.Points[i]);
            g.DrawLines(pen, pts);
            return;
        }

        if (a.Kind == AnnotationKind.Text && !string.IsNullOrEmpty(a.Text))
        {
            PointF p = P(a.Start);
            float fontPx = Math.Max(4f, a.FontSize * scale);
            using var font = TextFont(fontPx);
            using var shadow = new SolidBrush(Color.FromArgb(150, 0, 0, 0));
            using var brush = new SolidBrush(color);
            g.DrawString(a.Text, font, shadow, p.X + 1, p.Y + 2);
            g.DrawString(a.Text, font, brush, p.X, p.Y);
        }
    }

    SizeF MeasureText(string text, float fontPx)
    {
        using var bmp = new Bitmap(1, 1);
        using var g = Graphics.FromImage(bmp);
        using var font = TextFont(Math.Max(4f, fontPx));
        var size = g.MeasureString(string.IsNullOrEmpty(text) ? " " : text, font);
        return size;
    }

    RectangleF BoundingBox(Annotation a)
    {
        float scale = Math.Max(0.0001f, displayScale);
        switch (a.Kind)
        {
            case AnnotationKind.Rectangle:
            case AnnotationKind.Ellipse:
                var rectBox = RectBetween(a.Start, a.End);
                rectBox.Inflate(a.LineWidth / 2, a.LineWidth / 2);
                return rectBox;
            case AnnotationKind.Arrow:
                float head = Math.Max(a.LineWidth * 3.4f, 11f / scale);
                float pad = Math.Max(a.LineWidth / 2, head * 0.6f);
                var arrowBox = RectBetween(a.Start, a.End);
                arrowBox.Inflate(pad, pad);
                return arrowBox;
            case AnnotationKind.Pen:
                if (a.Points.Count == 0) return RectangleF.Empty;
                float minX = a.Points[0].X, maxX = a.Points[0].X, minY = a.Points[0].Y, maxY = a.Points[0].Y;
                foreach (var p in a.Points)
                {
                    minX = Math.Min(minX, p.X); maxX = Math.Max(maxX, p.X);
                    minY = Math.Min(minY, p.Y); maxY = Math.Max(maxY, p.Y);
                }
                float ppad = a.LineWidth / 2;
                return RectangleF.FromLTRB(minX - ppad, minY - ppad, maxX + ppad, maxY + ppad);
            case AnnotationKind.Text:
                var size = MeasureText(a.Text, a.FontSize);
                return new RectangleF(a.Start.X, a.Start.Y, size.Width, size.Height);
        }
        return RectangleF.Empty;
    }

    static RectangleF RectBetween(PointF a, PointF b)
    {
        return RectangleF.FromLTRB(Math.Min(a.X, b.X), Math.Min(a.Y, b.Y), Math.Max(a.X, b.X), Math.Max(a.Y, b.Y));
    }

    void DrawSelection(Graphics g, Annotation a)
    {
        var box = BoundingBox(a);
        var viewBox = new RectangleF(
            imageOrigin.X + box.X * displayScale,
            imageOrigin.Y + box.Y * displayScale,
            box.Width * displayScale,
            box.Height * displayScale);
        viewBox.Inflate(4, 4);
        using (var pen = new Pen(Color.FromArgb(0, 122, 255), 1.5f) { DashStyle = DashStyle.Dash })
        {
            g.DrawRectangle(pen, viewBox.X, viewBox.Y, viewBox.Width, viewBox.Height);
        }
        var handles = ResizeHandles(a);
        if (handles.Count == 0) return;
        using var fill = new SolidBrush(Color.White);
        using var stroke = new Pen(Color.FromArgb(0, 122, 255), 1.5f);
        foreach (var handle in handles)
        {
            PointF p = ToView(handle.Point);
            var r = new RectangleF(p.X - 4, p.Y - 4, 8, 8);
            using var path = RoundRect(r, 2);
            g.FillPath(fill, path);
            g.DrawPath(stroke, path);
        }
    }

    void DrawBar(Graphics g)
    {
        var barRect = new RectangleF(barX, barY, BarWidth, BarHeight);
        using (var path = RoundRect(barRect, BarHeight / 2))
        using (var bg = new SolidBrush(Color.FromArgb(246, 246, 246)))
        using (var border = new Pen(Color.FromArgb(36, 0, 0, 0), 1))
        {
            g.FillPath(bg, path);
            g.DrawPath(border, path);
        }

        using (var sep = new Pen(Color.FromArgb(34, 0, 0, 0), 1))
        {
            float[] seps = { 161, 342, 498 };
            foreach (var sx in seps)
                g.DrawLine(sep, barX + sx, barY + 10, barX + sx, barY + BarHeight - 10);
        }

        var accent = Color.FromArgb(0, 122, 255);
        var dark = Color.FromArgb(45, 45, 45);

        // tools
        for (int i = 0; i < ToolIds.Length; i++)
        {
            var rect = new RectangleF(barX + 10 + i * 30, barY + 5, 28, 28);
            bool active = tool.HasValue && ToolIds[(int)tool.Value] == ToolIds[i];
            DrawButtonBackground(g, rect, active, hoverId == "tool:" + ToolIds[i]);
            DrawToolIcon(g, i, rect, active ? accent : dark);
        }

        // swatches
        for (int i = 0; i < Palette.Length; i++)
        {
            var c = Palette[i];
            var rect = new RectangleF(barX + 170 + i * 18, barY + 11, 16, 16);
            bool selected = SameColor(c, currentColor);
            if (hoverId == "swatch:" + i)
            {
                using var hover = new SolidBrush(Color.FromArgb(18, 0, 0, 0));
                g.FillEllipse(hover, rect.X - 3, rect.Y - 3, 22, 22);
            }
            using (var brush = new SolidBrush(c))
            using (var outline = new Pen(Color.FromArgb(45, 0, 0, 0), 1))
            {
                g.FillEllipse(brush, rect);
                g.DrawEllipse(outline, rect);
            }
            if (selected)
            {
                using var ring = new Pen(accent, 2);
                g.DrawEllipse(ring, rect.X - 3, rect.Y - 3, 22, 22);
            }
        }

        // color well
        var wellRect = new RectangleF(barX + 316, barY + 9, 22, 20);
        if (hoverId == "colorWell")
        {
            using var hover = new SolidBrush(Color.FromArgb(18, 0, 0, 0));
            g.FillEllipse(hover, wellRect.X - 2, wellRect.Y - 1, 26, 24);
        }
        using (var brush = new SolidBrush(currentColor))
        using (var outline = new Pen(Color.FromArgb(70, 0, 0, 0), 1))
        {
            g.FillEllipse(brush, wellRect.X, wellRect.Y, wellRect.Width, wellRect.Height);
            g.DrawEllipse(outline, wellRect);
        }

        // width slider
        var sliderRect = new RectangleF(barX + 351, barY + 9, 96, 20);
        DrawSlider(g, sliderRect);

        // fill toggle
        var fillRect = new RectangleF(barX + 453, barY + 5, 28, 28);
        DrawButtonBackground(g, fillRect, fillEnabled, hoverId == "fill");
        using (var pen = new Pen(fillEnabled ? accent : dark, 1.6f))
        {
            var sq = new RectangleF(fillRect.X + 8, fillRect.Y + 9, 12, 12);
            if (fillEnabled)
            {
                using var brush = new SolidBrush(accent);
                g.FillRectangle(brush, sq);
            }
            g.DrawRectangle(pen, sq.X, sq.Y, sq.Width, sq.Height);
        }

        // right actions
        float right = barX + BarWidth - 10;
        (string id, string glyph)[] actions =
        {
            ("confirm", "\uE73E"),
            ("close", "\uE711"),
            ("save", "\uE74E"),
            ("pin", "\uE718"),
            ("copy", "\uE8C8"),
        };
        foreach (var (id, glyph) in actions)
        {
            var rect = new RectangleF(right - 28, barY + 5, 28, 28);
            right -= 30;
            if (id == "confirm")
            {
                using var brush = new SolidBrush(accent);
                g.FillEllipse(brush, rect.X + 2, rect.Y + 2, 24, 24);
                DrawGlyph(g, glyph, rect, Color.White, 14);
            }
            else
            {
                DrawButtonBackground(g, rect, false, hoverId == id);
                DrawGlyph(g, glyph, rect, id == "close" ? Color.FromArgb(110, 110, 110) : dark, 14);
            }
        }
        right -= 2;
        var undoRect = new RectangleF(right - 28, barY + 5, 28, 28);
        bool canUndo = undoStack.Count > 0;
        DrawButtonBackground(g, undoRect, false, canUndo && hoverId == "undo");
        DrawGlyph(g, "\uE7A7", undoRect, canUndo ? dark : Color.FromArgb(145, 145, 145), 14);
    }

    static bool SameColor(Color a, Color b)
    {
        return a.R == b.R && a.G == b.G && a.B == b.B;
    }

    static void DrawButtonBackground(Graphics g, RectangleF rect, bool selected, bool hover)
    {
        if (selected)
        {
            using var path = RoundRect(new RectangleF(rect.X + 1, rect.Y + 1, rect.Width - 2, rect.Height - 2), 6);
            using var brush = new SolidBrush(Color.FromArgb(46, 0, 122, 255));
            g.FillPath(brush, path);
        }
        else if (hover)
        {
            using var path = RoundRect(new RectangleF(rect.X + 1, rect.Y + 1, rect.Width - 2, rect.Height - 2), 6);
            using var brush = new SolidBrush(Color.FromArgb(26, 0, 0, 0));
            g.FillPath(brush, path);
        }
    }

    static void DrawGlyph(Graphics g, string glyph, RectangleF rect, Color color, float size)
    {
        using var font = IconFont(size);
        using var brush = new SolidBrush(color);
        using var format = new StringFormat { Alignment = StringAlignment.Center, LineAlignment = StringAlignment.Center };
        var box = new RectangleF(rect.X, rect.Y - 1, rect.Width, rect.Height);
        g.DrawString(glyph, font, brush, box, format);
    }

    static void DrawToolIcon(Graphics g, int toolIndex, RectangleF rect, Color color)
    {
        float cx = rect.X + rect.Width / 2f;
        float cy = rect.Y + rect.Height / 2f;
        if (toolIndex == 0)
        {
            using var pen = new Pen(color, 1.7f);
            g.DrawRectangle(pen, cx - 7, cy - 6, 14, 11);
        }
        else if (toolIndex == 1)
        {
            using var pen = new Pen(color, 1.7f);
            g.DrawEllipse(pen, cx - 7, cy - 6, 14, 12);
        }
        else if (toolIndex == 2)
        {
            using var pen = new Pen(color, 1.8f) { StartCap = LineCap.Round, EndCap = LineCap.Round, LineJoin = LineJoin.Round };
            g.DrawLine(pen, cx - 7, cy + 6, cx + 6, cy - 7);
            g.DrawLine(pen, cx + 6, cy - 7, cx + 5, cy - 1);
            g.DrawLine(pen, cx + 6, cy - 7, cx, cy - 6);
        }
        else if (toolIndex == 3)
        {
            using var pen = new Pen(color, 1.8f) { StartCap = LineCap.Round, EndCap = LineCap.Round, LineJoin = LineJoin.Round };
            g.DrawLine(pen, cx - 5, cy + 6, cx + 6, cy - 6);
            g.DrawLine(pen, cx + 2, cy - 6, cx + 6, cy - 6);
            g.DrawLine(pen, cx - 5, cy + 6, cx - 5, cy + 2);
        }
        else
        {
            using var font = UiFont(14, FontStyle.Bold);
            using var brush = new SolidBrush(color);
            using var format = new StringFormat { Alignment = StringAlignment.Center, LineAlignment = StringAlignment.Center };
            g.DrawString("Aa", font, brush, new RectangleF(rect.X - 2, rect.Y - 1, rect.Width + 4, rect.Height), format);
        }
    }

    void DrawSlider(Graphics g, RectangleF rect)
    {
        float trackX = rect.X + 2;
        float trackW = rect.Width - 4;
        float trackY = rect.Y + rect.Height / 2f;
        float fraction = Math.Clamp((currentLineWidth - 1f) / 23f, 0f, 1f);
        float knobX = trackX + fraction * trackW;

        using var track = new Pen(Color.FromArgb(42, 0, 0, 0), 4) { StartCap = LineCap.Round, EndCap = LineCap.Round };
        using var active = new Pen(Color.FromArgb(0, 122, 255), 4) { StartCap = LineCap.Round, EndCap = LineCap.Round };
        g.DrawLine(track, trackX, trackY, trackX + trackW, trackY);
        if (knobX > trackX + 0.5f)
            g.DrawLine(active, trackX, trackY, knobX, trackY);
        using var knob = new SolidBrush(Color.White);
        using var knobPen = new Pen(Color.FromArgb(60, 0, 0, 0), 1);
        g.FillEllipse(knob, knobX - 8, trackY - 8, 16, 16);
        g.DrawEllipse(knobPen, knobX - 8, trackY - 8, 16, 16);
    }

    // ---------- bar hit testing ----------

    readonly struct BarHit
    {
        public readonly string Id;
        public readonly RectangleF Rect;
        public BarHit(string id, float x, float y, float w, float h)
        {
            Id = id;
            Rect = new RectangleF(x, y, w, h);
        }
    }

    List<BarHit> BarHits()
    {
        var list = new List<BarHit>();
        for (int i = 0; i < ToolIds.Length; i++)
            list.Add(new BarHit("tool:" + ToolIds[i], barX + 10 + i * 30, barY + 3, 30, 32));
        for (int i = 0; i < Palette.Length; i++)
            list.Add(new BarHit("swatch:" + i, barX + 170 + i * 18 - 1, barY + 8, 20, 22));
        list.Add(new BarHit("colorWell", barX + 314, barY + 7, 28, 24));
        list.Add(new BarHit("slider", barX + 347, barY + 4, 104, 30));
        list.Add(new BarHit("fill", barX + 451, barY + 3, 32, 32));
        float right = barX + BarWidth - 10;
        string[] actions = { "confirm", "close", "save", "pin", "copy" };
        foreach (var action in actions)
        {
            list.Add(new BarHit(action, right - 28, barY + 3, 30, 32));
            right -= 30;
        }
        right -= 2;
        list.Add(new BarHit("undo", right - 28, barY + 3, 30, 32));
        return list;
    }

    void UpdateSliderFromX(float clientX)
    {
        float trackX = barX + 351 + 2;
        float trackW = 96 - 4;
        float fraction = Math.Clamp((clientX - trackX) / trackW, 0f, 1f);
        currentLineWidth = 1f + fraction * 23f;
    }

    // ---------- mouse events ----------

    void OnLeftDown(PointF point)
    {
        if (barY <= point.Y && point.Y <= barY + BarHeight && barX <= point.X && point.X <= barX + BarWidth)
        {
            CommitText();
            foreach (var hit in BarHits())
            {
                if (!hit.Rect.Contains(point)) continue;
                HandleBarClick(hit.Id, point);
                return;
            }
            if (!fullScreen) StartWindowDrag();
            return;
        }

        if (!canvasRect.Contains(point))
        {
            if (!fullScreen) StartWindowDrag();
            return;
        }

        if (activeEdit != default)
        {
            CommitText();
            return;
        }

        var raw = ToImage(point);
        var anchor = ClampedImage(raw);
        pendingTextEditIndex = -1;

        if (selectedIndex >= 0 && selectedIndex < annotations.Count)
        {
            var handle = HandleHit(anchor);
            if (handle.HasValue)
            {
                StartResize(selectedIndex, handle.Value);
                return;
            }
        }
        int hitIndex = HitIndex(anchor);
        if (hitIndex >= 0)
        {
            if (selectedIndex == hitIndex && annotations[hitIndex].Kind == AnnotationKind.Text)
                pendingTextEditIndex = hitIndex;
            StartMove(hitIndex, anchor);
            return;
        }

        selectedIndex = -1;
        if (tool == null)
        {
            if (!fullScreen) StartWindowDrag();
            Render();
            return;
        }

        if (tool == AnnotationKind.Text)
        {
            if (!fullScreen && (raw.X < 0 || raw.Y < 0 || raw.X > source.Width || raw.Y > source.Height)) return;
            BeginText(anchor);
            return;
        }

        if (!fullScreen && (raw.X < 0 || raw.Y < 0 || raw.X > source.Width || raw.Y > source.Height)) return;

        float lineWidth = Math.Max(1.2f, currentLineWidth / Math.Max(0.0001f, displayScale));
        var annotation = new Annotation
        {
            Kind = tool.Value,
            Color = currentColor,
            LineWidth = lineWidth,
            Start = anchor,
            End = anchor,
            Filled = fillEnabled,
        };
        undoStack.Add(CloneAnnotations(annotations));
        if (annotation.Kind == AnnotationKind.Pen)
            annotation.Points.Add(anchor);
        draft = annotation;
        PInvoke.SetCapture(Handle);
        Render();
    }

    void HandleBarClick(string id, PointF point)
    {
        if (id.StartsWith("tool:", StringComparison.Ordinal))
        {
            var name = id[5..];
            int index = Array.IndexOf(ToolIds, name);
            if (index < 0) return;
            var picked = (AnnotationKind)index;
            tool = tool == picked ? null : picked;
            selectedIndex = -1;
            Render();
            return;
        }
        if (id.StartsWith("swatch:", StringComparison.Ordinal))
        {
            if (int.TryParse(id[7..], out var i) && i >= 0 && i < Palette.Length)
            {
                currentColor = Palette[i];
                Render();
            }
            return;
        }
        if (id == "colorWell")
        {
            var picked = PickColor(Handle, currentColor);
            PInvoke.SetForegroundWindow(Handle);
            PInvoke.SetFocus(Handle);
            if (picked.HasValue)
            {
                currentColor = picked.Value;
                Render();
            }
            return;
        }
        if (id == "slider")
        {
            PInvoke.SetCapture(Handle);
            draggingSlider = true;
            UpdateSliderFromX(point.X);
            Render();
            return;
        }
        if (id == "fill")
        {
            fillEnabled = !fillEnabled;
            Program.Settings.EditorFillEnabled = fillEnabled;
            Program.SaveSettings();
            Render();
            return;
        }
        if (id == "undo")
        {
            Undo();
            return;
        }
        if (id == "copy") { CopyImage(); return; }
        if (id == "pin") { PinImage(); return; }
        if (id == "save") { SaveImage(); return; }
        if (id == "close") { Close(); return; }
        if (id == "confirm") { ConfirmEdit(); return; }
    }

    void StartWindowDrag()
    {
        PInvoke.SetCapture(Handle);
        PInvoke.GetCursorPos(out var cursor);
        windowDragCursor = new Point(cursor.X, cursor.Y);
        windowDragOrigin = new Point(windowX, windowY);
        draggingWindow = true;
    }

    void UpdateWindowDrag()
    {
        PInvoke.GetCursorPos(out var cursor);
        int nx = windowDragOrigin.X + cursor.X - windowDragCursor.X;
        int ny = windowDragOrigin.Y + cursor.Y - windowDragCursor.Y;
        var vs = VirtualScreen();
        const int keep = 80;
        nx = Math.Clamp(nx, vs.Left - panelW + keep, vs.Right - keep);
        ny = Math.Clamp(ny, vs.Top - panelH + keep, vs.Bottom - keep);
        if (nx == windowX && ny == windowY) return;
        windowX = nx;
        windowY = ny;
        PInvoke.SetWindowPos(Handle, HWND.Null, nx, ny, 0, 0, SET_WINDOW_POS_FLAGS.SWP_NOSIZE | SET_WINDOW_POS_FLAGS.SWP_NOZORDER);
    }

    void OnMouseMove(PointF point)
    {
        if (panning)
        {
            PInvoke.GetCursorPos(out var pc);
            imageOrigin = new PointF(panStartOrigin.X + pc.X - panStartCursor.X, panStartOrigin.Y + pc.Y - panStartCursor.Y);
            ClampOrigin();
            Render();
            return;
        }
        if (draggingSlider)
        {
            UpdateSliderFromX(point.X);
            Render();
            return;
        }
        if (draggingWindow)
        {
            UpdateWindowDrag();
            return;
        }
        if (resizeIndex >= 0)
        {
            if (resizeOriginal == null) return;
            var p = ClampedImage(ToImage(point));
            if (!resizeChanged)
            {
                if (resizeSnapshot != null) undoStack.Add(resizeSnapshot);
                resizeChanged = true;
            }
            annotations[resizeIndex] = Resized(resizeOriginal, resizeHandle, p);
            Render();
            return;
        }
        if (moveIndex >= 0)
        {
            if (moveOriginal == null) return;
            var p = ClampedImage(ToImage(point));
            float dx = p.X - moveStart.X;
            float dy = p.Y - moveStart.Y;
            float scale = Math.Max(0.0001f, displayScale);
            if (!moveChanged)
            {
                if (MathF.Sqrt(dx * dx + dy * dy) * scale < 1.5f) return;
                pendingTextEditIndex = -1;
                if (moveSnapshot != null) undoStack.Add(moveSnapshot);
                moveChanged = true;
            }
            var box = BoundingBox(moveOriginal);
            float minDx = -box.X;
            float maxDx = Math.Max(minDx, source.Width - box.Right);
            dx = Math.Clamp(dx, minDx, maxDx);
            float minDy = -box.Y;
            float maxDy = Math.Max(minDy, source.Height - box.Bottom);
            dy = Math.Clamp(dy, minDy, maxDy);
            annotations[moveIndex] = Translated(moveOriginal, dx, dy);
            Render();
            return;
        }
        if (draft != null)
        {
            var p = ClampedImage(ToImage(point));
            if (draft.Kind == AnnotationKind.Pen)
            {
                if (draft.Points.Count > 0)
                {
                    var last = draft.Points[^1];
                    if (MathF.Sqrt((p.X - last.X) * (p.X - last.X) + (p.Y - last.Y) * (p.Y - last.Y)) * displayScale < 1.2f)
                        return;
                }
                draft.Points.Add(p);
            }
            else
            {
                draft.End = p;
            }
            Render();
            return;
        }

        string nextHover = "";
        if (barY <= point.Y && point.Y <= barY + BarHeight)
        {
            foreach (var hit in BarHits())
            {
                if (hit.Rect.Contains(point)) { nextHover = hit.Id; break; }
            }
        }
        if (nextHover != hoverId)
        {
            hoverId = nextHover;
            Render();
        }
    }

    void OnLeftUp(PointF point)
    {
        PInvoke.ReleaseCapture();
        if (draggingSlider)
        {
            draggingSlider = false;
            Program.Settings.EditorLineWidth = currentLineWidth;
            Program.SaveSettings();
            return;
        }
        if (draggingWindow)
        {
            draggingWindow = false;
            return;
        }
        if (resizeIndex >= 0)
        {
            resizeIndex = -1;
            resizeHandle = ResizeHandle.None;
            resizeOriginal = null;
            resizeSnapshot = null;
            resizeChanged = false;
            Render();
            return;
        }
        if (moveIndex >= 0)
        {
            int pending = pendingTextEditIndex;
            bool moved = moveChanged;
            moveIndex = -1;
            moveOriginal = null;
            moveSnapshot = null;
            moveStart = default;
            moveChanged = false;
            pendingTextEditIndex = -1;
            if (!moved && pending >= 0 && pending < annotations.Count && annotations[pending].Kind == AnnotationKind.Text)
            {
                BeginEditingText(pending);
                return;
            }
            Render();
            return;
        }
        if (draft == null) return;
        var p = ClampedImage(ToImage(point));
        if (draft.Kind == AnnotationKind.Pen)
            draft.Points.Add(p);
        else
            draft.End = p;
        var annotation = draft;
        draft = null;
        float scale = Math.Max(0.0001f, displayScale);
        bool valid;
        switch (annotation.Kind)
        {
            case AnnotationKind.Pen:
                valid = annotation.Points.Count >= 2;
                break;
            case AnnotationKind.Arrow:
                float dx = annotation.End.X - annotation.Start.X;
                float dy = annotation.End.Y - annotation.Start.Y;
                valid = MathF.Sqrt(dx * dx + dy * dy) * scale >= 6;
                break;
            default:
                valid = MathF.Abs(annotation.End.X - annotation.Start.X) * scale >= 5
                    && MathF.Abs(annotation.End.Y - annotation.Start.Y) * scale >= 5;
                break;
        }
        if (valid)
        {
            annotations.Add(annotation);
        }
        else if (undoStack.Count > 0)
        {
            undoStack.RemoveAt(undoStack.Count - 1);
        }
        Render();
    }

    void OnWheel(WPARAM wParam, LPARAM lParam, bool horizontal)
    {
        int delta = (short)((wParam.Value >> 16) & 0xFFFF);
        if (delta == 0) return;
        var screen = ScreenPoint(lParam);
        var view = new PointF(screen.X - windowX, screen.Y - windowY);
        bool ctrl = (PInvoke.GetKeyState(VkControl) & 0x8000) != 0;
        if (ctrl)
        {
            float factor = MathF.Pow(1.0015f, delta);
            ZoomBy(factor, view);
        }
        else if (AdjustTextSize(MathF.Pow(1.1f, delta / 120f)).HasValue)
        {
            return;
        }
        else if (horizontal)
        {
            PanBy(delta / 120f * 48f, 0);
        }
        else
        {
            PanBy(0, delta / 120f * 48f);
        }
    }

    // ---------- key handling ----------

    void HandleKey(int key)
    {
        if (activeEdit != default)
        {
            return;
        }
        bool ctrl = (PInvoke.GetKeyState(VkControl) & 0x8000) != 0;
        if (key == VkEscape)
        {
            Close();
            return;
        }
        if (key == VkReturn)
        {
            ConfirmEdit();
            return;
        }
        if (ctrl)
        {
            switch (key)
            {
                case 'Z': Undo(); return;
                case 'C': CopyImage(); return;
                case 'S': SaveImage(); return;
                case VkOemPlus:
                case VkAdd:
                    ZoomBy(1.25f, new PointF(canvasRect.X + canvasRect.Width / 2f, canvasRect.Y + canvasRect.Height / 2f));
                    return;
                case VkOemMinus:
                case VkSubtract:
                    ZoomBy(0.8f, new PointF(canvasRect.X + canvasRect.Width / 2f, canvasRect.Y + canvasRect.Height / 2f));
                    return;
                case '0':
                    ResetZoom();
                    return;
                default:
                    return;
            }
        }
        if (key == VkDelete || key == VkBack)
        {
            DeleteSelectedOrLast();
            return;
        }
        char ch = char.ToLowerInvariant((char)key);
        if (ch == 'v') { tool = null; selectedIndex = -1; Render(); return; }
        if (ch == 'f')
        {
            fillEnabled = !fillEnabled;
            Program.Settings.EditorFillEnabled = fillEnabled;
            Program.SaveSettings();
            Render();
            return;
        }
        int index = Array.IndexOf(ToolShortcuts, ch.ToString());
        if (index >= 0)
        {
            var picked = (AnnotationKind)index;
            tool = tool == picked ? null : picked;
            selectedIndex = -1;
            Render();
        }
    }

    // ---------- editing actions ----------

    List<Annotation> CloneAnnotations(List<Annotation> list)
    {
        var copy = new List<Annotation>(list.Count);
        foreach (var a in list) copy.Add(a.Clone());
        return copy;
    }

    void Undo()
    {
        CommitText();
        if (undoStack.Count == 0) return;
        var previous = undoStack[^1];
        undoStack.RemoveAt(undoStack.Count - 1);
        annotations.Clear();
        annotations.AddRange(previous);
        selectedIndex = -1;
        moveIndex = -1;
        resizeIndex = -1;
        Render();
    }

    void DeleteSelectedOrLast()
    {
        CommitText();
        if (annotations.Count == 0) return;
        int index = selectedIndex >= 0 && selectedIndex < annotations.Count ? selectedIndex : annotations.Count - 1;
        undoStack.Add(CloneAnnotations(annotations));
        annotations.RemoveAt(index);
        selectedIndex = -1;
        Render();
    }

    void StartMove(int index, PointF point)
    {
        PInvoke.SetCapture(Handle);
        selectedIndex = index;
        moveIndex = index;
        moveStart = point;
        moveOriginal = annotations[index].Clone();
        moveSnapshot = CloneAnnotations(annotations);
        moveChanged = false;
        Render();
    }

    void StartResize(int index, ResizeHandle handle)
    {
        PInvoke.SetCapture(Handle);
        moveIndex = -1;
        selectedIndex = index;
        resizeIndex = index;
        resizeHandle = handle;
        resizeOriginal = annotations[index].Clone();
        resizeSnapshot = CloneAnnotations(annotations);
        resizeChanged = false;
        Render();
    }

    enum ResizeHandle
    {
        None, TopLeft, Top, TopRight, Right, BottomRight, Bottom, BottomLeft, Left, ArrowStart, ArrowEnd
    }

    readonly struct HandlePoint
    {
        public readonly ResizeHandle Kind;
        public readonly PointF Point;
        public HandlePoint(ResizeHandle kind, PointF point)
        {
            Kind = kind;
            Point = point;
        }
    }

    List<HandlePoint> ResizeHandles(Annotation a)
    {
        var list = new List<HandlePoint>();
        if (a.Kind == AnnotationKind.Rectangle || a.Kind == AnnotationKind.Ellipse)
        {
            var r = RectBetween(a.Start, a.End);
            float mx = r.X + r.Width / 2f;
            float my = r.Y + r.Height / 2f;
            list.Add(new HandlePoint(ResizeHandle.TopLeft, new PointF(r.Left, r.Top)));
            list.Add(new HandlePoint(ResizeHandle.Top, new PointF(mx, r.Top)));
            list.Add(new HandlePoint(ResizeHandle.TopRight, new PointF(r.Right, r.Top)));
            list.Add(new HandlePoint(ResizeHandle.Right, new PointF(r.Right, my)));
            list.Add(new HandlePoint(ResizeHandle.BottomRight, new PointF(r.Right, r.Bottom)));
            list.Add(new HandlePoint(ResizeHandle.Bottom, new PointF(mx, r.Bottom)));
            list.Add(new HandlePoint(ResizeHandle.BottomLeft, new PointF(r.Left, r.Bottom)));
            list.Add(new HandlePoint(ResizeHandle.Left, new PointF(r.Left, my)));
        }
        else if (a.Kind == AnnotationKind.Arrow)
        {
            list.Add(new HandlePoint(ResizeHandle.ArrowStart, a.Start));
            list.Add(new HandlePoint(ResizeHandle.ArrowEnd, a.End));
        }
        else if (a.Kind == AnnotationKind.Text)
        {
            var r = BoundingBox(a);
            float mx = r.X + r.Width / 2f;
            float my = r.Y + r.Height / 2f;
            list.Add(new HandlePoint(ResizeHandle.TopLeft, new PointF(r.Left, r.Top)));
            list.Add(new HandlePoint(ResizeHandle.Top, new PointF(mx, r.Top)));
            list.Add(new HandlePoint(ResizeHandle.TopRight, new PointF(r.Right, r.Top)));
            list.Add(new HandlePoint(ResizeHandle.Right, new PointF(r.Right, my)));
            list.Add(new HandlePoint(ResizeHandle.BottomRight, new PointF(r.Right, r.Bottom)));
            list.Add(new HandlePoint(ResizeHandle.Bottom, new PointF(mx, r.Bottom)));
            list.Add(new HandlePoint(ResizeHandle.BottomLeft, new PointF(r.Left, r.Bottom)));
            list.Add(new HandlePoint(ResizeHandle.Left, new PointF(r.Left, my)));
        }
        return list;
    }

    ResizeHandle? HandleHit(PointF point)
    {
        if (selectedIndex < 0 || selectedIndex >= annotations.Count) return null;
        float radius = 9f / Math.Max(0.0001f, displayScale);
        ResizeHandle? best = null;
        float bestDistance = float.MaxValue;
        foreach (var handle in ResizeHandles(annotations[selectedIndex]))
        {
            float dx = point.X - handle.Point.X;
            float dy = point.Y - handle.Point.Y;
            float d = MathF.Sqrt(dx * dx + dy * dy);
            if (d <= radius && d < bestDistance)
            {
                bestDistance = d;
                best = handle.Kind;
            }
        }
        return best;
    }

    Annotation Resized(Annotation original, ResizeHandle handle, PointF point)
    {
        var copy = original.Clone();
        float scale = Math.Max(0.0001f, displayScale);
        float x = Math.Clamp(point.X, 0, source.Width);
        float y = Math.Clamp(point.Y, 0, source.Height);
        if (original.Kind == AnnotationKind.Text && handle != ResizeHandle.ArrowStart && handle != ResizeHandle.ArrowEnd)
        {
            var box = BoundingBox(original);
            float textMinSide = Math.Max(4f, 12f / scale);
            float tLeft = box.Left, tRight = box.Right, tTop = box.Top, tBottom = box.Bottom;
            switch (handle)
            {
                case ResizeHandle.TopLeft:
                    tLeft = Math.Min(x, tRight - textMinSide);
                    tTop = Math.Min(y, tBottom - textMinSide);
                    break;
                case ResizeHandle.Top:
                    tTop = Math.Min(y, tBottom - textMinSide);
                    break;
                case ResizeHandle.TopRight:
                    tRight = Math.Max(x, tLeft + textMinSide);
                    tTop = Math.Min(y, tBottom - textMinSide);
                    break;
                case ResizeHandle.Right:
                    tRight = Math.Max(x, tLeft + textMinSide);
                    break;
                case ResizeHandle.BottomRight:
                    tRight = Math.Max(x, tLeft + textMinSide);
                    tBottom = Math.Max(y, tTop + textMinSide);
                    break;
                case ResizeHandle.Bottom:
                    tBottom = Math.Max(y, tTop + textMinSide);
                    break;
                case ResizeHandle.BottomLeft:
                    tLeft = Math.Min(x, tRight - textMinSide);
                    tBottom = Math.Max(y, tTop + textMinSide);
                    break;
                case ResizeHandle.Left:
                    tLeft = Math.Min(x, tRight - textMinSide);
                    break;
            }
            float widthRatio = Math.Max(textMinSide, tRight - tLeft) / Math.Max(0.001f, box.Width);
            float heightRatio = Math.Max(textMinSide, tBottom - tTop) / Math.Max(0.001f, box.Height);
            float factor;
            switch (handle)
            {
                case ResizeHandle.Left:
                case ResizeHandle.Right:
                    factor = widthRatio;
                    break;
                case ResizeHandle.Top:
                case ResizeHandle.Bottom:
                    factor = heightRatio;
                    break;
                default:
                    factor = (widthRatio + heightRatio) / 2f;
                    break;
            }
            float newFont = Math.Clamp(original.FontSize * factor, 10f / scale, 240f / scale);
            float actual = newFont / Math.Max(0.001f, original.FontSize);
            float scaledWidth = box.Width * actual;
            float scaledHeight = box.Height * actual;
            float newLeft = box.Left;
            float newTop = box.Top;
            switch (handle)
            {
                case ResizeHandle.Left:
                case ResizeHandle.TopLeft:
                case ResizeHandle.BottomLeft:
                    newLeft = box.Right - scaledWidth;
                    break;
            }
            switch (handle)
            {
                case ResizeHandle.Top:
                case ResizeHandle.TopLeft:
                case ResizeHandle.TopRight:
                    newTop = box.Bottom - scaledHeight;
                    break;
            }
            copy.FontSize = newFont;
            copy.Start = new PointF(newLeft, newTop);
            return copy;
        }
        float minSide = Math.Max(2f, 6f / scale);
        if (handle == ResizeHandle.ArrowStart)
        {
            copy.Start = point;
            return copy;
        }
        if (handle == ResizeHandle.ArrowEnd)
        {
            copy.End = point;
            return copy;
        }
        var r = RectBetween(original.Start, original.End);
        float left = r.Left, right = r.Right, top = r.Top, bottom = r.Bottom;
        switch (handle)
        {
            case ResizeHandle.TopLeft:
                left = Math.Min(x, right - minSide);
                top = Math.Min(y, bottom - minSide);
                break;
            case ResizeHandle.Top:
                top = Math.Min(y, bottom - minSide);
                break;
            case ResizeHandle.TopRight:
                right = Math.Max(x, left + minSide);
                top = Math.Min(y, bottom - minSide);
                break;
            case ResizeHandle.Right:
                right = Math.Max(x, left + minSide);
                break;
            case ResizeHandle.BottomRight:
                right = Math.Max(x, left + minSide);
                bottom = Math.Max(y, top + minSide);
                break;
            case ResizeHandle.Bottom:
                bottom = Math.Max(y, top + minSide);
                break;
            case ResizeHandle.BottomLeft:
                left = Math.Min(x, right - minSide);
                bottom = Math.Max(y, top + minSide);
                break;
            case ResizeHandle.Left:
                left = Math.Min(x, right - minSide);
                break;
        }
        copy.Start = new PointF(left, top);
        copy.End = new PointF(right, bottom);
        return copy;
    }

    Annotation Translated(Annotation annotation, float dx, float dy)
    {
        var copy = annotation.Clone();
        copy.Start = new PointF(copy.Start.X + dx, copy.Start.Y + dy);
        copy.End = new PointF(copy.End.X + dx, copy.End.Y + dy);
        if (copy.Points.Count > 0)
        {
            for (int i = 0; i < copy.Points.Count; i++)
                copy.Points[i] = new PointF(copy.Points[i].X + dx, copy.Points[i].Y + dy);
        }
        return copy;
    }

    static float DistanceToSegment(PointF p, PointF a, PointF b)
    {
        float dx = b.X - a.X;
        float dy = b.Y - a.Y;
        float len2 = dx * dx + dy * dy;
        if (len2 <= 0.0001f) return MathF.Sqrt((p.X - a.X) * (p.X - a.X) + (p.Y - a.Y) * (p.Y - a.Y));
        float t = Math.Clamp(((p.X - a.X) * dx + (p.Y - a.Y) * dy) / len2, 0f, 1f);
        float qx = a.X + dx * t;
        float qy = a.Y + dy * t;
        return MathF.Sqrt((p.X - qx) * (p.X - qx) + (p.Y - qy) * (p.Y - qy));
    }

    int HitIndex(PointF point)
    {
        float scale = Math.Max(0.0001f, displayScale);
        float slop = 9f / scale;
        for (int index = annotations.Count - 1; index >= 0; index--)
        {
            var a = annotations[index];
            if (a.Kind == AnnotationKind.Rectangle || a.Kind == AnnotationKind.Ellipse)
            {
                var r = RectBetween(a.Start, a.End);
                float tolerance = Math.Max(slop, a.LineWidth / 2f + 5f / scale);
                float distance;
                if (a.Kind == AnnotationKind.Ellipse)
                {
                    float rx = Math.Max(r.Width / 2f, 0.001f);
                    float ry = Math.Max(r.Height / 2f, 0.001f);
                    float nx = (point.X - (r.Left + r.Width / 2f)) / rx;
                    float ny = (point.Y - (r.Top + r.Height / 2f)) / ry;
                    distance = MathF.Abs(MathF.Sqrt(nx * nx + ny * ny) - 1f) * Math.Min(rx, ry);
                }
                else
                {
                    float dx = Math.Max(Math.Max(r.Left - point.X, 0), point.X - r.Right);
                    float dy = Math.Max(Math.Max(r.Top - point.Y, 0), point.Y - r.Bottom);
                    float outside = MathF.Sqrt(dx * dx + dy * dy);
                    if (outside > 0)
                    {
                        distance = outside;
                    }
                    else
                    {
                        distance = Math.Min(
                            Math.Min(point.X - r.Left, r.Right - point.X),
                            Math.Min(point.Y - r.Top, r.Bottom - point.Y));
                    }
                }
                if (distance <= tolerance) return index;
            }
            else if (a.Kind == AnnotationKind.Arrow)
            {
                float tolerance = Math.Max(slop, a.LineWidth / 2f + 4f / scale);
                float head = Math.Max(a.LineWidth * 3.4f, 11f / scale);
                float angle = MathF.Atan2(a.End.Y - a.Start.Y, a.End.X - a.Start.X);
                var left = new PointF(a.End.X - head * MathF.Cos(angle - 0.5f), a.End.Y - head * MathF.Sin(angle - 0.5f));
                var right = new PointF(a.End.X - head * MathF.Cos(angle + 0.5f), a.End.Y - head * MathF.Sin(angle + 0.5f));
                if (DistanceToSegment(point, a.Start, a.End) <= tolerance
                    || DistanceToSegment(point, a.End, left) <= tolerance
                    || DistanceToSegment(point, a.End, right) <= tolerance)
                {
                    return index;
                }
            }
            else if (a.Kind == AnnotationKind.Pen)
            {
                if (a.Points.Count == 0) continue;
                float tolerance = Math.Max(slop, a.LineWidth / 2f + 3f / scale);
                if (a.Points.Count == 1)
                {
                    var first = a.Points[0];
                    float d = MathF.Sqrt((point.X - first.X) * (point.X - first.X) + (point.Y - first.Y) * (point.Y - first.Y));
                    if (d <= tolerance) return index;
                }
                else
                {
                    for (int i = 0; i < a.Points.Count - 1; i++)
                    {
                        if (DistanceToSegment(point, a.Points[i], a.Points[i + 1]) <= tolerance)
                            return index;
                    }
                }
            }
            else if (a.Kind == AnnotationKind.Text)
            {
                var box = BoundingBox(a);
                box.Inflate(6f / scale, 6f / scale);
                if (box.Contains(point)) return index;
            }
        }
        return -1;
    }

    // ---------- text editing ----------

    void BeginText(PointF anchor)
    {
        CommitText();
        OpenTextEditor(
            anchor,
            "",
            currentTextViewSize / Math.Max(0.0001f, displayScale),
            currentTextViewSize,
            currentColor,
            -1);
    }

    void BeginEditingText(int index)
    {
        CommitText();
        if (index < 0 || index >= annotations.Count || annotations[index].Kind != AnnotationKind.Text) return;
        var annotation = annotations[index];
        OpenTextEditor(
            annotation.Start,
            annotation.Text,
            annotation.FontSize,
            Math.Max(10f, annotation.FontSize * displayScale),
            annotation.Color,
            index);
    }

    void OpenTextEditor(PointF anchor, string initial, float fontPx, float fontViewSize, Color color, int editingIndex)
    {
        textAnchor = anchor;
        textFontPx = fontPx;
        activeTextColor = color;
        editingTextIndex = editingIndex;
        activeTextFontViewSize = fontViewSize;
        var view = ToView(anchor);
        int sx = windowX + (int)MathF.Round(view.X);
        int sy = windowY + (int)MathF.Round(view.Y) - 2;
        int width = Math.Max(120, Math.Min(320, panelW - (int)MathF.Round(view.X) - 24));
        int height = 30;
        var style = WINDOW_STYLE.WS_POPUP | WINDOW_STYLE.WS_VISIBLE | (WINDOW_STYLE)0x0080u | WINDOW_STYLE.WS_BORDER;
        var edit = Program.CreateRawWindow(
            WINDOW_EX_STYLE.WS_EX_TOPMOST | WINDOW_EX_STYLE.WS_EX_TOOLWINDOW,
            "EDIT",
            "",
            style,
            sx, sy, width, height,
            Handle);
        if (edit.IsNull) return;
        activeEdit = edit;
        if (!string.IsNullOrEmpty(initial))
        {
            PInvoke.SetWindowText(edit, initial);
        }
        try
        {
            var font = PInvoke.CreateFont(
                -(int)MathF.Round(fontViewSize), 0, 0, 0, 600, 0, 0, 0, 1, 0, 0, 0, 0, "Microsoft YaHei UI");
            activeEditFont = font;
            PInvoke.SendMessage(edit, WmSetFont, new WPARAM((nuint)(nint)font.DangerousGetHandle()), 1);
        }
        catch
        {
            // 字体创建失败时仍使用默认字体
        }
        var old = PInvoke.SetWindowLongPtr(edit, WINDOW_LONG_PTR_INDEX.GWL_WNDPROC, Marshal.GetFunctionPointerForDelegate(EditProcDelegate));
        if (old != 0)
        {
            editOwners[edit] = this;
            editOriginals[edit] = Marshal.GetDelegateForFunctionPointer<WNDPROC>(old);
        }
        PInvoke.ShowWindow(edit, SHOW_WINDOW_CMD.SW_SHOW);
        PInvoke.SetForegroundWindow(Handle);
        PInvoke.SetFocus(edit);
        if (!string.IsNullOrEmpty(initial))
        {
            int length = initial.Length;
            PInvoke.SendMessage(edit, 0x00B1, new WPARAM((nuint)length), new LPARAM(length));
        }
        Render();
    }

    static LRESULT EditWndProc(HWND hwnd, uint msg, WPARAM wParam, LPARAM lParam)
    {
        if (msg == WmKeyDown && editOwners.TryGetValue(hwnd, out var owner))
        {
            int vk = (int)wParam.Value;
            if (vk == VkReturn)
            {
                PInvoke.PostMessage(owner.Handle, WmCommitEdit, 0, 0);
                return default;
            }
            if (vk == VkEscape)
            {
                PInvoke.PostMessage(owner.Handle, WmCancelEdit, 0, 0);
                return default;
            }
        }
        if (editOriginals.TryGetValue(hwnd, out var original))
        {
            return PInvoke.CallWindowProc(original, hwnd, msg, wParam, lParam);
        }
        return PInvoke.DefWindowProc(hwnd, msg, wParam, lParam);
    }

    void CommitText()
    {
        if (activeEdit == default) return;
        var edit = activeEdit;
        activeEdit = default;
        Span<char> buffer = stackalloc char[1024];
        int len = PInvoke.GetWindowText(edit, buffer);
        string text = len > 0 ? new string(buffer[..Math.Min(len, buffer.Length)]).Trim() : "";
        int editingIndex = editingTextIndex;
        editingTextIndex = -1;
        editOwners.Remove(edit);
        PInvoke.DestroyWindow(edit);
        editOriginals.Remove(edit);
        activeEditFont?.Dispose();
        activeEditFont = null;
        if (editingIndex >= 0 && editingIndex < annotations.Count)
        {
            var original = annotations[editingIndex];
            if (string.IsNullOrEmpty(text))
            {
                undoStack.Add(CloneAnnotations(annotations));
                annotations.RemoveAt(editingIndex);
                if (selectedIndex == editingIndex || selectedIndex >= annotations.Count)
                    selectedIndex = -1;
            }
            else if (text != original.Text || activeTextColor.ToArgb() != original.Color.ToArgb() || MathF.Abs(textFontPx - original.FontSize) > 0.001f)
            {
                undoStack.Add(CloneAnnotations(annotations));
                annotations[editingIndex].Text = text;
                annotations[editingIndex].Color = activeTextColor;
                annotations[editingIndex].FontSize = textFontPx;
            }
        }
        else if (!string.IsNullOrEmpty(text))
        {
            undoStack.Add(CloneAnnotations(annotations));
            annotations.Add(new Annotation
            {
                Kind = AnnotationKind.Text,
                Color = activeTextColor,
                LineWidth = Math.Max(1f, textFontPx * 0.12f),
                Start = textAnchor,
                End = textAnchor,
                Text = text,
                FontSize = textFontPx,
            });
        }
        PInvoke.SetFocus(Handle);
        Render();
    }

    void CancelText()
    {
        if (activeEdit == default) return;
        var edit = activeEdit;
        activeEdit = default;
        editingTextIndex = -1;
        editOwners.Remove(edit);
        PInvoke.DestroyWindow(edit);
        editOriginals.Remove(edit);
        activeEditFont?.Dispose();
        activeEditFont = null;
        PInvoke.SetFocus(Handle);
        Render();
    }

    // ---------- color dialog ----------

    static unsafe Color? PickColor(HWND owner, Color initial)
    {
        fixed (uint* colors = customColors)
        {
            uint rgb = (uint)(initial.R | (initial.G << 8) | (initial.B << 16));
            var cc = new CHOOSECOLORW
            {
                lStructSize = (uint)Marshal.SizeOf<CHOOSECOLORW>(),
                hwndOwner = owner,
                rgbResult = new COLORREF(rgb),
                lpCustColors = (COLORREF*)colors,
                Flags = CHOOSECOLOR_FLAGS.CC_RGBINIT | CHOOSECOLOR_FLAGS.CC_FULLOPEN,
            };
            if (!PInvoke.ChooseColor(ref cc)) return null;
            uint value = cc.rgbResult.Value;
            return Color.FromArgb((int)(value & 0xFF), (int)((value >> 8) & 0xFF), (int)((value >> 16) & 0xFF));
        }
    }

    // ---------- outputs ----------

    Bitmap Flatten()
    {
        var output = new Bitmap(source.Width, source.Height, PixelFormat.Format32bppArgb);
        using var g = Graphics.FromImage(output);
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;
        g.DrawImage(source, 0, 0, source.Width, source.Height);
        foreach (var annotation in annotations)
            DrawAnnotation(g, annotation, 1f, PointF.Empty);
        return output;
    }

    void ConfirmEdit()
    {
        CommitText();
        using var flat = Flatten();
        Program.PutImageOnClipboard(flat, suppressListener: true);
        Program.UpdateHistoryFromEditor(item, flat, "编辑后的截图");
        Close();
    }

    void CopyImage()
    {
        CommitText();
        using var flat = Flatten();
        Program.PutImageOnClipboard(flat, suppressListener: true);
        Program.UpdateHistoryFromEditor(item, flat, "编辑后的截图");
        Close();
    }

    void PinImage()
    {
        CommitText();
        using var flat = Flatten();
        Program.UpdateHistoryFromEditor(item, flat, "编辑后的截图");
        Program.PinItem(item);
        Close();
    }

    void SaveImage()
    {
        CommitText();
        using var flat = Flatten();
        var folder = Program.MediaFolder(pictures: true);
        var stamp = DateTime.Now.ToString("yyyy-MM-dd HH-mm-ss");
        var path = Path.Combine(folder, $"截图 {stamp}.png");
        int suffix = 2;
        while (File.Exists(path))
        {
            path = Path.Combine(folder, $"截图 {stamp}-{suffix}.png");
            suffix++;
        }
        flat.Save(path, ImageFormat.Png);
        Program.UpdateHistoryFromEditor(item, flat, Path.GetFileName(path));
        Close();
    }

    public void Close()
    {
        CancelText();
        if (!Handle.IsNull)
            PInvoke.DestroyWindow(Handle);
    }
}
