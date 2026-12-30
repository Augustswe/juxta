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

enum LabelAnchor
{
    Top = 0,
    Inside = 1,
    Bottom = 2,
}

static class LabelAnchorExtensions
{
    public static LabelAnchor Next(this LabelAnchor a) => a switch
    {
        LabelAnchor.Top => LabelAnchor.Inside,
        LabelAnchor.Inside => LabelAnchor.Bottom,
        _ => LabelAnchor.Top,
    };

    public static string Title(this LabelAnchor a) => a switch
    {
        LabelAnchor.Top => "框上方",
        LabelAnchor.Inside => "框内居中",
        _ => "框下方",
    };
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
    public float MaxWidth;
    public Guid Id = Guid.NewGuid();
    public Guid? AttachedId;
    public LabelAnchor Anchor = LabelAnchor.Top;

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
            MaxWidth = MaxWidth,
            Id = Id,
            AttachedId = AttachedId,
            Anchor = Anchor,
        };
    }
}

/// <summary>截图完成后直接在原位置浮出图片和一条小工具栏，在图上标注、移动、缩放，确认后复制并更新最近一张。</summary>
sealed class ScreenshotEditor
{
    const uint WmDestroy = 0x0002;
    const uint WmSetCursor = 0x0020;
    const uint WmCtlColorEdit = 0x0133;
    const uint WmKeyDown = 0x0100;
    const uint WmKeyUp = 0x0101;
    const uint WmChar = 0x0102;
    const uint WmMouseMove = 0x0200;
    const uint WmLButtonDown = 0x0201;
    const uint WmLButtonUp = 0x0202;
    const uint WmRButtonUp = 0x0205;
    const uint WmMButtonDown = 0x0207;
    const uint WmMButtonUp = 0x0208;
    const uint WmMouseWheel = 0x020A;
    const uint WmMouseHWheel = 0x020E;
    const uint WmPaste = 0x0302;
    const uint WmCommitEdit = 0x8001;
    const uint WmCancelEdit = 0x8002;
    const uint WmResizeEdit = 0x8003;
    const uint WmSetFont = 0x0030;
    const uint EmSetMargins = 0x00D3;

    const int VkReturn = 0x0D;
    const int VkEscape = 0x1B;
    const int VkDelete = 0x2E;
    const int VkBack = 0x08;
    const int VkControl = 0x11;
    const int VkShift = 0x10;
    const int VkTab = 0x09;
    const int VkOemPlus = 0xBB;
    const int VkAdd = 0x6B;
    const int VkOemMinus = 0xBD;
    const int VkSubtract = 0x6D;

    const float BarWidth = 686;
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
    static readonly int[] BarSwatchIndices = { 0, 2, 4 };
    static readonly string[] PaletteNames = { "红色", "橙色", "黄色", "绿色", "蓝色", "紫色", "白色", "黑色" };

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
    int panelW;
    int panelH;
    RectangleF canvasRect;
    float barX;
    float barY;
    readonly HWND previousForeground;
    readonly Rectangle anchorRect;

    int windowX;
    int windowY;
    float baseScale = 1;
    float displayScale = 1;
    PointF imageOrigin;
    readonly List<Annotation> annotations = new();
    readonly List<List<Annotation>> undoStack = new();

    // OCR & inline translation state
    bool ocrMode;
    bool ocrLoading;
    List<OcrLine> ocrLines = [];
    HashSet<int> ocrSelected = [];
    HashSet<int> ocrHovered = [];
    int hoverOcrIndex = -1;
    OcrSidePanelWindow? ocrSidePanel;
    CancellationTokenSource? ocrCts;

    sealed record TranslationBubble(RectangleF Box, string Text, string SourceText);
    sealed record PlacedBubble(RectangleF Rect, string Text, string SourceText);
    bool translationRunning;
    List<TranslationBubble> translationBubbles = [];
    List<PlacedBubble> placedBubbles = [];
    CancellationTokenSource? translationCts;
    (int X, int Y, int W, int H, RectangleF Canvas, float BarX, float BarY, PointF Origin)? translationBaseLayout;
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

    // 可编辑裁剪框（图像像素坐标，左上角原点）
    bool cropEditing;
    RectangleF? cropRect;
    ResizeHandle cropDragHandle;
    RectangleF? cropDragOriginal;
    PointF cropMoveStart;
    bool cropMoving;
    bool cropChanged;

    // inline text
    HWND activeEdit;
    PointF textAnchor;
    PointF textCommitAnchor;
    float textMaxWidthPx;
    float textFontPx = 36;
    Color activeTextColor = Color.Red;
    int editingTextIndex = -1;
    int pendingTextEditIndex = -1;
    Guid? activeTextShapeId;
    LabelAnchor activeTextAnchor = LabelAnchor.Top;
    long lastCanvasClickTick;
    Point lastCanvasClickPoint;
    float currentTextViewSize = TextFontView;
    float activeTextFontViewSize = TextFontView;
    DateTime lastTextResizeAt = DateTime.MinValue;
    IDisposable? activeEditFont;
    HBRUSH activeEditBrush;

    ScreenshotEditor(CaptureItem item, bool fullScreen, Rectangle anchor, RectangleF? initialCrop = null)
    {
        this.item = item;
        this.fullScreen = fullScreen;
        this.anchorRect = anchor;
        source = item.Image;
        if (initialCrop is { } ic)
        {
            var clamped = RectangleF.Intersect(ic, new RectangleF(0, 0, source.Width, source.Height));
            if (clamped.Width >= 12 && clamped.Height >= 12 &&
                (clamped.Width < source.Width - 2 || clamped.Height < source.Height - 2))
            {
                cropRect = clamped;
            }
        }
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

    public static void Open(CaptureItem item, bool fullScreen, Rectangle anchor, RectangleF? initialCrop = null)
    {
        Program.CloseEditor();
        var editor = new ScreenshotEditor(item, fullScreen, anchor, initialCrop);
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
            case WmSetCursor:
                if (UpdateEditorCursor()) return new LRESULT(1);
                break;
            case WmCtlColorEdit:
                if (activeEdit != default && activeTextShapeId != null && !activeEditBrush.IsNull && (HWND)lParam.Value == activeEdit)
                {
                    unsafe
                    {
                        var hdc = new HDC((nint)wParam.Value);
                        PInvoke.SetBkMode(hdc, BACKGROUND_MODE.TRANSPARENT);
                        PInvoke.SetTextColor(hdc, new COLORREF(0x00FFFFFF));
                        return new LRESULT((nint)activeEditBrush.Value);
                    }
                }
                break;
            case WmLButtonDown:
                OnLeftDown(ClientPoint(lParam));
                return default;
            case WmMouseMove:
                OnMouseMove(ClientPoint(lParam));
                return default;
            case WmLButtonUp:
                OnLeftUp(ClientPoint(lParam));
                return default;
            case WmRButtonUp:
                OnRightUp(ClientPoint(lParam));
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
            case WmResizeEdit:
                RelayoutTextEditor();
                return default;
            case WmDestroy:
                CancelText();
                DisposeActiveEditBrush();
                ocrCts?.Cancel();
                translationCts?.Cancel();
                SpeechService.Stop();
                CloseOcrSidePanel();
                CancelText();
                DisposeActiveEditBrush();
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
        if (translationBaseLayout.HasValue) CollapseCanvasForTranslations();
        float scale = Math.Max(0.0001f, displayScale);
        float next = Math.Clamp(scale * factor, baseScale * 0.2f, baseScale * 10f);
        if (MathF.Abs(next - scale) < 0.0001f) return;

        if (fullScreen)
        {
            float ix = (anchor.X - imageOrigin.X) / scale;
            float iy = (anchor.Y - imageOrigin.Y) / scale;
            displayScale = next;
            imageOrigin = new PointF(anchor.X - ix * next, anchor.Y - iy * next);
            ClampOrigin();
            Render();
            return;
        }

        var work = ScreenOf(new Point(windowX + panelW / 2, windowY + panelH / 2)).work;
        float desiredImgW = MathF.Round(source.Width * next);
        float desiredImgH = MathF.Round(source.Height * next);
        float maxW = Math.Max(BarWidth, work.Width - 24f);
        float maxH = Math.Max(160f, work.Height - BarHeight - BarGap - 24f);
        float canvasW = Math.Clamp(desiredImgW, Math.Min(desiredImgW, maxW), maxW);
        float canvasH = Math.Clamp(desiredImgH, Math.Min(desiredImgH, maxH), maxH);
        int newPanelW = (int)MathF.Max(canvasW, BarWidth);
        int newPanelH = (int)(canvasH + BarGap + BarHeight);
        float newCanvasX = MathF.Round((newPanelW - canvasW) / 2f);

        float oldCenterX = windowX + panelW / 2f;
        float oldCenterY = windowY + canvasRect.Height / 2f;
        int newWinX = Math.Clamp((int)MathF.Round(oldCenterX - newPanelW / 2f), work.X + 8, Math.Max(work.X + 8, work.Right - newPanelW - 8));
        int newWinY = Math.Clamp((int)MathF.Round(oldCenterY - canvasH / 2f), work.Y + 8, Math.Max(work.Y + 8, work.Bottom - newPanelH - 8));

        float ixImg = (anchor.X - imageOrigin.X) / scale;
        float iyImg = (anchor.Y - imageOrigin.Y) / scale;

        windowX = newWinX;
        windowY = newWinY;
        panelW = newPanelW;
        panelH = newPanelH;
        canvasRect = new RectangleF(newCanvasX, 0, canvasW, canvasH);
        barX = (panelW - BarWidth) / 2f;
        barY = canvasH + BarGap;
        displayScale = next;

        if (desiredImgW <= canvasW && desiredImgH <= canvasH)
        {
            CenterImage();
        }
        else
        {
            imageOrigin = new PointF(newCanvasX + canvasW / 2f - ixImg * next, canvasH / 2f - iyImg * next);
            ClampOrigin();
        }
        PInvoke.SetWindowPos(Handle, HWND.Null, windowX, windowY, panelW, panelH, SET_WINDOW_POS_FLAGS.SWP_NOZORDER);
        Render();
    }

    void ResetZoom()
    {
        CommitText();
        if (translationBaseLayout.HasValue) CollapseCanvasForTranslations();
        displayScale = baseScale;
        if (!fullScreen)
        {
            var work = ScreenOf(new Point(windowX + panelW / 2, windowY + panelH / 2)).work;
            float shownW = MathF.Round(source.Width * baseScale);
            float shownH = MathF.Round(source.Height * baseScale);
            panelW = (int)MathF.Max(shownW, BarWidth);
            panelH = (int)(shownH + BarGap + BarHeight);
            float canvasX = MathF.Round((panelW - shownW) / 2f);
            canvasRect = new RectangleF(canvasX, 0, shownW, shownH);
            barX = (panelW - BarWidth) / 2f;
            barY = shownH + BarGap;
            windowX = Math.Clamp(windowX, work.X + 8, Math.Max(work.X + 8, work.Right - panelW - 8));
            windowY = Math.Clamp(windowY, work.Y + 8, Math.Max(work.Y + 8, work.Bottom - panelH - 8));
            PInvoke.SetWindowPos(Handle, HWND.Null, windowX, windowY, panelW, panelH, SET_WINDOW_POS_FLAGS.SWP_NOZORDER);
        }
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
                    -(int)MathF.Round(nextView), 0, 0, 0, activeTextShapeId != null ? 400 : 600, 0, 0, 0, 1, 0, 0, 0, 0, "Microsoft YaHei UI");
                var previous = activeEditFont;
                activeEditFont = replacement;
                PInvoke.SendMessage(activeEdit, WmSetFont, new WPARAM((nuint)(nint)replacement.DangerousGetHandle()), 1);
                previous?.Dispose();
                RelayoutTextEditor();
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
            RepositionSingleAttachedLabelAt(selectedIndex);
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
            if (cropEditing && cropRect is { } activeCrop)
            {
                DrawCropOverlay(g, activeCrop);
            }
            else
            {
                DrawImageBoundary(g, new RectangleF(
                    imageOrigin.X,
                    imageOrigin.Y,
                    source.Width * displayScale,
                    source.Height * displayScale));
            }
            if (selectedIndex >= 0 && selectedIndex < annotations.Count)
            {
                DrawSelection(g, annotations[selectedIndex]);
            }
            g.Restore(state);
            if (ocrMode)
            {
                DrawOcrOverlay(g);
            }
            if (translationBubbles.Count > 0)
            {
                DrawTranslationBubbles(g);
            }
            DrawBar(g);
        }
        Layered.Show(Handle, bitmap, 1f);
    }

    void DrawCropOverlay(Graphics g, RectangleF crop)
    {
        var imgRect = new RectangleF(
            imageOrigin.X,
            imageOrigin.Y,
            source.Width * displayScale,
            source.Height * displayScale);
        var viewCrop = new RectangleF(
            imageOrigin.X + crop.X * displayScale,
            imageOrigin.Y + crop.Y * displayScale,
            crop.Width * displayScale,
            crop.Height * displayScale);

        using (var path = new GraphicsPath(FillMode.Alternate))
        {
            path.AddRectangle(imgRect);
            path.AddRectangle(viewCrop);
            using var dim = new SolidBrush(Color.FromArgb(148, 0, 0, 0));
            g.FillPath(dim, path);
        }

        using (var pen = new Pen(Color.FromArgb(0, 122, 255), 2f))
        {
            g.DrawRectangle(pen, viewCrop.X, viewCrop.Y, viewCrop.Width, viewCrop.Height);
        }

        PointF[] pts =
        [
            new(viewCrop.Left, viewCrop.Top),
            new(viewCrop.Left + viewCrop.Width / 2f, viewCrop.Top),
            new(viewCrop.Right, viewCrop.Top),
            new(viewCrop.Right, viewCrop.Top + viewCrop.Height / 2f),
            new(viewCrop.Right, viewCrop.Bottom),
            new(viewCrop.Left + viewCrop.Width / 2f, viewCrop.Bottom),
            new(viewCrop.Left, viewCrop.Bottom),
            new(viewCrop.Left, viewCrop.Top + viewCrop.Height / 2f),
        ];
        using (var fill = new SolidBrush(Color.White))
        using (var ring = new Pen(Color.FromArgb(0, 122, 255), 1.5f))
        {
            foreach (var pt in pts)
            {
                var dot = new RectangleF(pt.X - 4f, pt.Y - 4f, 8f, 8f);
                g.FillEllipse(fill, dot);
                g.DrawEllipse(ring, dot);
            }
        }

        if (cropDragHandle != ResizeHandle.None || cropMoving)
        {
            string label = $"{(int)MathF.Round(crop.Width)} × {(int)MathF.Round(crop.Height)}";
            using var font = new Font("Segoe UI", 11.5f, FontStyle.Bold, GraphicsUnit.Pixel);
            var ts = g.MeasureString(label, font);
            float lx = Math.Clamp(viewCrop.Left, imgRect.Left + 4, Math.Max(imgRect.Left + 4, imgRect.Right - ts.Width - 14));
            float ly = viewCrop.Top - ts.Height - 10 >= imgRect.Top
                ? viewCrop.Top - ts.Height - 8
                : Math.Min(imgRect.Bottom - ts.Height - 6, viewCrop.Top + 6);
            var pill = new RectangleF(lx, ly, ts.Width + 10, ts.Height + 4);
            using var bg = new SolidBrush(Color.FromArgb(185, 0, 0, 0));
            using var pillPath = RoundRect(pill, 4);
            g.FillPath(bg, pillPath);
            using var fg = new SolidBrush(Color.White);
            g.DrawString(label, font, fg, pill.X + 5, pill.Y + 2);
        }
    }

    ResizeHandle? CropHandleHit(PointF point, bool allowEdges)
    {
        if (cropRect is not { } crop) return null;
        float scale = Math.Max(0.0001f, displayScale);
        float radius = 10f / scale;
        float mx = crop.X + crop.Width / 2f;
        float my = crop.Y + crop.Height / 2f;
        (ResizeHandle Kind, PointF Pt)[] handles =
        [
            (ResizeHandle.TopLeft, new PointF(crop.Left, crop.Top)),
            (ResizeHandle.Top, new PointF(mx, crop.Top)),
            (ResizeHandle.TopRight, new PointF(crop.Right, crop.Top)),
            (ResizeHandle.Right, new PointF(crop.Right, my)),
            (ResizeHandle.BottomRight, new PointF(crop.Right, crop.Bottom)),
            (ResizeHandle.Bottom, new PointF(mx, crop.Bottom)),
            (ResizeHandle.BottomLeft, new PointF(crop.Left, crop.Bottom)),
            (ResizeHandle.Left, new PointF(crop.Left, my)),
        ];
        ResizeHandle? best = null;
        float bestDist = float.MaxValue;
        foreach (var h in handles)
        {
            float d = MathF.Sqrt((point.X - h.Pt.X) * (point.X - h.Pt.X) + (point.Y - h.Pt.Y) * (point.Y - h.Pt.Y));
            if (d <= radius && d < bestDist)
            {
                bestDist = d;
                best = h.Kind;
            }
        }
        if (best.HasValue) return best;
        if (!allowEdges) return null;
        float edgeSlop = 6f / scale;
        bool withinX = point.X >= crop.Left - edgeSlop && point.X <= crop.Right + edgeSlop;
        bool withinY = point.Y >= crop.Top - edgeSlop && point.Y <= crop.Bottom + edgeSlop;
        if (withinX && MathF.Abs(point.Y - crop.Top) <= edgeSlop) return ResizeHandle.Top;
        if (withinX && MathF.Abs(point.Y - crop.Bottom) <= edgeSlop) return ResizeHandle.Bottom;
        if (withinY && MathF.Abs(point.X - crop.Left) <= edgeSlop) return ResizeHandle.Left;
        if (withinY && MathF.Abs(point.X - crop.Right) <= edgeSlop) return ResizeHandle.Right;
        return null;
    }

    Rectangle RoundedCropRect(RectangleF crop)
    {
        int x = Math.Clamp((int)MathF.Round(crop.X), 0, Math.Max(0, source.Width - 1));
        int y = Math.Clamp((int)MathF.Round(crop.Y), 0, Math.Max(0, source.Height - 1));
        int w = Math.Clamp((int)MathF.Round(crop.Width), 1, Math.Max(1, source.Width - x));
        int h = Math.Clamp((int)MathF.Round(crop.Height), 1, Math.Max(1, source.Height - y));
        return new Rectangle(x, y, w, h);
    }

    unsafe bool UpdateEditorCursor()
    {
        if (ocrMode)
        {
            PInvoke.SetCursor(PInvoke.LoadCursor(default, (char*)32512));
            return true;
        }
        if (!PInvoke.GetCursorPos(out var screenPt)) return false;
        var pt = new PointF(screenPt.X - windowX, screenPt.Y - windowY);
        if (!canvasRect.Contains(pt))
        {
            PInvoke.SetCursor(PInvoke.LoadCursor(default, (char*)32512));
            return true;
        }
        var imgPt = ClampedImage(ToImage(pt));
        int cursorId = tool == null ? 32512 : 32515;
        if (cropEditing && cropRect is { } crop)
        {
            var handle = cropDragHandle != ResizeHandle.None ? cropDragHandle : CropHandleHit(imgPt, allowEdges: tool == null);
            if (handle.HasValue && handle.Value != ResizeHandle.None)
            {
                cursorId = handle.Value switch
                {
                    ResizeHandle.TopLeft or ResizeHandle.BottomRight => 32642,
                    ResizeHandle.TopRight or ResizeHandle.BottomLeft => 32643,
                    ResizeHandle.Left or ResizeHandle.Right => 32644,
                    ResizeHandle.Top or ResizeHandle.Bottom => 32645,
                    _ => cursorId,
                };
            }
            else if (tool == null && (cropMoving || (HitIndex(imgPt) < 0 && crop.Contains(imgPt))))
            {
                cursorId = 32646;
            }
        }
        PInvoke.SetCursor(PInvoke.LoadCursor(default, (char*)cursorId));
        return true;
    }

    bool HasAppliedCrop()
    {
        if (cropRect is not { } r) return false;
        return r.X > 0.5f || r.Y > 0.5f || r.Right < source.Width - 0.5f || r.Bottom < source.Height - 0.5f;
    }

    void OnCropChanged()
    {
        ocrLines = [];
        if (ocrMode) ExitOcrMode();
        if (translationBubbles.Count > 0) ClearTranslationBubbles();
    }

    void ToggleCropMode()
    {
        CommitText();
        cropEditing = !cropEditing;
        if (cropEditing && cropRect == null)
            cropRect = new RectangleF(0, 0, source.Width, source.Height);
        cropDragHandle = ResizeHandle.None;
        cropDragOriginal = null;
        cropMoving = false;
        cropChanged = false;
        Render();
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

    static Font TextFont(float size, bool bold = true)
    {
        return new Font("Microsoft YaHei UI", size, bold ? FontStyle.Bold : FontStyle.Regular, GraphicsUnit.Pixel);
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
            using var font = TextFont(fontPx, a.AttachedId == null);
            using var fmt = TextStringFormat();
            g.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;
            var textBrush = new SolidBrush(a.AttachedId != null ? Color.White : color);
            using var _ = textBrush;
            if (a.AttachedId != null)
            {
                // 与框线同色的实色底牌 + 白色文字
                float padX = Math.Max(2f, a.FontSize * 0.42f) * scale;
                float padY = Math.Max(1f, a.FontSize * 0.2f) * scale;
                var textSize = MeasureText(a.Text, a.FontSize, a.MaxWidth, false);
                var badgeRect = new RectangleF(
                    p.X - padX,
                    p.Y - padY,
                    textSize.Width * scale + padX * 2f,
                    textSize.Height * scale + padY * 2f);
                using var path = RoundRect(badgeRect, Math.Min(4f * scale, badgeRect.Height / 3f));
                using var badgeFill = new SolidBrush(color);
                g.FillPath(badgeFill, path);
            }
            if (a.MaxWidth > 0)
            {
                var layoutRect = new RectangleF(p.X, p.Y, a.MaxWidth * scale + 2f, 10000f);
                g.DrawString(a.Text, font, textBrush, layoutRect, fmt);
            }
            else
            {
                g.DrawString(a.Text, font, textBrush, p.X, p.Y, fmt);
            }
        }
    }

    static StringFormat TextStringFormat()
    {
        var fmt = new StringFormat(StringFormat.GenericTypographic);
        fmt.FormatFlags |= StringFormatFlags.MeasureTrailingSpaces;
        return fmt;
    }

    SizeF MeasureText(string text, float fontPx, float maxWidth = 0, bool bold = true)
    {
        using var bmp = new Bitmap(1, 1);
        using var g = Graphics.FromImage(bmp);
        g.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;
        using var font = TextFont(Math.Max(4f, fontPx), bold);
        using var fmt = TextStringFormat();
        var sample = string.IsNullOrEmpty(text) ? " " : text;
        if (maxWidth > 0)
            return g.MeasureString(sample, font, new SizeF(maxWidth, 10000f), fmt);
        return g.MeasureString(sample, font, PointF.Empty, fmt);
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
                var size = MeasureText(a.Text, a.FontSize, a.MaxWidth, a.AttachedId == null);
                if (a.AttachedId != null)
                {
                    float padX = Math.Max(2f, a.FontSize * 0.42f);
                    float padY = Math.Max(1f, a.FontSize * 0.2f);
                    return RectangleF.FromLTRB(a.Start.X - padX, a.Start.Y - padY, a.Start.X + size.Width + padX, a.Start.Y + size.Height + padY);
                }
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
            float[] seps = { 161, 256, 376 };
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

        // 3 common swatches (red, yellow, blue)
        for (int idx = 0; idx < BarSwatchIndices.Length; idx++)
        {
            int paletteIdx = BarSwatchIndices[idx];
            var c = Palette[paletteIdx];
            var rect = new RectangleF(barX + 170 + idx * 18, barY + 11, 16, 16);
            bool selected = SameColor(c, currentColor);
            if (hoverId == "swatch:" + paletteIdx)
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

        // palette well (click for more colors + custom color)
        var wellRect = new RectangleF(barX + 226, barY + 9, 22, 20);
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
        var sliderRect = new RectangleF(barX + 265, barY + 9, 72, 20);
        DrawSlider(g, sliderRect);

        // fill toggle
        var fillRect = new RectangleF(barX + 343, barY + 5, 28, 28);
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
        (string id, string glyph, bool isText)[] actions =
        {
            ("confirm", "\uE73E", false),
            ("close", "\uE711", false),
            ("save", "\uE74E", false),
            ("pin", "\uE718", false),
            ("copy", "\uE8C8", false),
            ("translate", "译", true),
            ("ocr", "字", true),
            ("crop", "裁", true),
        };
        foreach (var (id, glyph, isText) in actions)
        {
            var rect = new RectangleF(right - 28, barY + 5, 28, 28);
            right -= 30;
            if (id == "confirm")
            {
                using var brush = new SolidBrush(accent);
                g.FillEllipse(brush, rect.X + 2, rect.Y + 2, 24, 24);
                DrawGlyph(g, glyph, rect, Color.White, 14);
            }
            else if (id == "ocr")
            {
                DrawButtonBackground(g, rect, ocrMode || ocrLoading, hoverId == id);
                DrawTextButtonGlyph(g, ocrLoading ? "…" : glyph, rect, (ocrMode || ocrLoading) ? accent : dark);
            }
            else if (id == "crop")
            {
                bool active = cropEditing || HasAppliedCrop();
                DrawButtonBackground(g, rect, active, hoverId == id);
                DrawTextButtonGlyph(g, glyph, rect, active ? accent : dark);
            }
            else if (id == "translate")
            {
                bool active = translationRunning || translationBubbles.Count > 0;
                DrawButtonBackground(g, rect, active, hoverId == id);
                DrawTextButtonGlyph(g, translationRunning ? "×" : glyph, rect, translationRunning ? Color.FromArgb(255, 59, 48) : (active ? accent : dark));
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

    static void DrawTextButtonGlyph(Graphics g, string text, RectangleF rect, Color color)
    {
        using var font = UiFont(13.5f, FontStyle.Bold);
        using var brush = new SolidBrush(color);
        using var format = new StringFormat { Alignment = StringAlignment.Center, LineAlignment = StringAlignment.Center };
        g.DrawString(text, font, brush, rect, format);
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
        for (int idx = 0; idx < BarSwatchIndices.Length; idx++)
        {
            int paletteIdx = BarSwatchIndices[idx];
            list.Add(new BarHit("swatch:" + paletteIdx, barX + 170 + idx * 18 - 1, barY + 8, 20, 22));
        }
        list.Add(new BarHit("colorWell", barX + 224, barY + 7, 28, 24));
        list.Add(new BarHit("slider", barX + 261, barY + 4, 80, 30));
        list.Add(new BarHit("fill", barX + 341, barY + 3, 32, 32));
        float right = barX + BarWidth - 10;
        string[] actions = { "confirm", "close", "save", "pin", "copy", "translate", "ocr", "crop" };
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
        float trackX = barX + 265 + 2;
        float trackW = 72 - 4;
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
            StartWindowDrag();
            return;
        }

        if (placedBubbles.Count > 0)
        {
            for (int i = placedBubbles.Count - 1; i >= 0; i--)
            {
                if (placedBubbles[i].Rect.Contains(point))
                {
                    Program.WriteTextToClipboard(placedBubbles[i].Text);
                    return;
                }
            }
        }

        if (ocrMode)
        {
            if (canvasRect.Contains(point))
            {
                int hit = OcrLineIndexAt(point);
                if (hit >= 0)
                {
                    ocrSidePanel?.FocusFromEditor(hit);
                    return;
                }
            }
            StartWindowDrag();
            return;
        }

        if (!canvasRect.Contains(point))
        {
            StartWindowDrag();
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

        long nowTick = Environment.TickCount64;
        bool isDoubleClick = nowTick - lastCanvasClickTick <= 420
            && Math.Abs(point.X - lastCanvasClickPoint.X) <= 5
            && Math.Abs(point.Y - lastCanvasClickPoint.Y) <= 5;
        lastCanvasClickTick = isDoubleClick ? 0 : nowTick;
        lastCanvasClickPoint = new Point((int)MathF.Round(point.X), (int)MathF.Round(point.Y));

        if (isDoubleClick)
        {
            int dblHit = HitIndex(anchor);
            if (dblHit >= 0)
            {
                if (IsAttachableShape(annotations[dblHit].Kind))
                {
                    BeginAttachedLabel(dblHit);
                    return;
                }
                if (annotations[dblHit].Kind == AnnotationKind.Text && annotations[dblHit].AttachedId != null)
                {
                    BeginEditingText(dblHit);
                    return;
                }
            }
        }

        if (selectedIndex >= 0 && selectedIndex < annotations.Count)
        {
            var handle = HandleHit(anchor);
            if (handle.HasValue)
            {
                StartResize(selectedIndex, handle.Value);
                return;
            }
        }
        var cropHandle = cropEditing ? CropHandleHit(anchor, allowEdges: tool == null) : null;
        if (cropHandle.HasValue && cropRect is { } currentCrop)
        {
            selectedIndex = -1;
            cropDragHandle = cropHandle.Value;
            cropDragOriginal = currentCrop;
            cropMoving = false;
            cropChanged = false;
            PInvoke.SetCapture(Handle);
            Render();
            return;
        }
        int hitIndex = HitIndex(anchor);
        if (hitIndex >= 0)
        {
            int moveTarget = hitIndex;
            int? selection = null;
            if (annotations[hitIndex].Kind == AnnotationKind.Text && annotations[hitIndex].AttachedId is { } aid)
            {
                int sIdx = FindShapeIndex(aid);
                if (sIdx >= 0)
                {
                    moveTarget = sIdx;
                    selection = hitIndex;
                    pendingTextEditIndex = hitIndex;
                }
            }
            else if (selectedIndex == hitIndex && annotations[hitIndex].Kind == AnnotationKind.Text)
            {
                pendingTextEditIndex = hitIndex;
            }
            StartMove(moveTarget, anchor, selection);
            return;
        }

        selectedIndex = -1;
        if (tool == null)
        {
            if (cropEditing && cropRect is { } moveCrop && moveCrop.Contains(anchor))
            {
                cropDragHandle = ResizeHandle.None;
                cropDragOriginal = moveCrop;
                cropMoveStart = anchor;
                cropMoving = true;
                cropChanged = false;
                PInvoke.SetCapture(Handle);
                Render();
                return;
            }
            StartWindowDrag();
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

    void OnRightUp(PointF point)
    {
        if (barY <= point.Y && point.Y <= barY + BarHeight && barX <= point.X && point.X <= barX + BarWidth)
        {
            foreach (var hit in BarHits())
            {
                if (hit.Rect.Contains(point) && hit.Id == "translate")
                {
                    ShowTranslationLanguageMenu();
                    return;
                }
            }
        }
        if (placedBubbles.Count > 0)
        {
            for (int i = placedBubbles.Count - 1; i >= 0; i--)
            {
                if (placedBubbles[i].Rect.Contains(point))
                {
                    ShowBubbleContextMenu(placedBubbles[i], point);
                    return;
                }
            }
        }
        if (!ocrMode)
        {
            int hit = HitIndex(ClampedImage(ToImage(point)));
            if (hit >= 0)
            {
                CommitText();
                selectedIndex = hit;
                Render();
                ShowAnnotationContextMenu(hit, point);
            }
        }
    }

    unsafe void ShowBubbleContextMenu(PlacedBubble bubble, PointF point)
    {
        var menu = PInvoke.CreatePopupMenu();
        bool speaking = SpeechService.ActiveRole == SpeechRole.EditorBubble;
        fixed (char* s1 = speaking ? "停止朗读" : "朗读译文")
            PInvoke.AppendMenu(menu, MENU_ITEM_FLAGS.MF_STRING, 1, s1);
        if (!string.IsNullOrWhiteSpace(bubble.SourceText))
        {
            fixed (char* s2 = "朗读原文")
                PInvoke.AppendMenu(menu, MENU_ITEM_FLAGS.MF_STRING, 2, s2);
        }
        fixed (char* s3 = "查看音标 / 注音")
            PInvoke.AppendMenu(menu, MENU_ITEM_FLAGS.MF_STRING, 3, s3);
        fixed (char* s4 = "发送到翻译面板精查…")
            PInvoke.AppendMenu(menu, MENU_ITEM_FLAGS.MF_STRING, 4, s4);
        PInvoke.AppendMenu(menu, MENU_ITEM_FLAGS.MF_SEPARATOR, 0, default(PCWSTR));
        fixed (char* s5 = "复制译文")
            PInvoke.AppendMenu(menu, MENU_ITEM_FLAGS.MF_STRING, 5, s5);

        int sx = windowX + (int)point.X;
        int sy = windowY + (int)point.Y;
        PInvoke.SetForegroundWindow(Handle);
        int cmd = PInvoke.TrackPopupMenuEx(menu, 0x0100, sx, sy, Handle, null);
        PInvoke.DestroyMenu(menu);

        var srcTrimmed = bubble.SourceText.Trim();
        switch (cmd)
        {
            case 1:
                SpeechService.Toggle(bubble.Text, null, SpeechRole.EditorBubble);
                break;
            case 2:
                SpeechService.Speak(srcTrimmed, null, SpeechRole.EditorBubble);
                break;
            case 3:
            {
                var target = PhoneticService.IsShortEnglishLookup(srcTrimmed) ? srcTrimmed : bubble.Text;
                var lang = PhoneticService.IsShortEnglishLookup(srcTrimmed)
                    ? TranslationLanguage.Resolve("en")
                    : TranslationLanguage.EffectiveTarget(srcTrimmed);
                LookupAndShowBubblePhonetic(target, lang);
                break;
            }
            case 4:
                TranslationPanelWindow.ShowWithText(string.IsNullOrEmpty(srcTrimmed) ? bubble.Text : srcTrimmed);
                break;
            case 5:
                Program.WriteTextToClipboard(bubble.Text);
                break;
        }
    }

    void LookupAndShowBubblePhonetic(string target, TranslationLanguage? lang)
    {
        _ = Task.Run(async () =>
        {
            try
            {
                var info = await PhoneticService.LookupExplicitAsync(target, lang);
                Program.RunOnUi(() =>
                {
                    if (Current != this) return;
                    var msg = info != null
                        ? $"{target}\n{info.SourceLabel}：{info.DisplaySummary}"
                        : "暂未查到该内容的音标或注音";
                    PInvoke.MessageBox(Handle, msg, "音标与注音", MESSAGEBOX_STYLE.MB_OK | MESSAGEBOX_STYLE.MB_ICONINFORMATION);
                });
            }
            catch (Exception ex)
            {
                Program.RunOnUi(() =>
                {
                    if (Current == this)
                        PInvoke.MessageBox(Handle, "查询音标失败：" + ex.Message, "音标与注音", MESSAGEBOX_STYLE.MB_OK | MESSAGEBOX_STYLE.MB_ICONERROR);
                });
            }
        });
    }

    void HandleBarClick(string id, PointF point)
    {
        if (id.StartsWith("tool:", StringComparison.Ordinal))
        {
            if (ocrMode) ExitOcrMode();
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
            ShowPaletteMenu();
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
        if (id == "ocr") { ToggleOcrMode(); return; }
        if (id == "crop") { ToggleCropMode(); return; }
        if (id == "translate") { ToggleInlineTranslation(); return; }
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
        int dx = nx - windowX;
        int dy = ny - windowY;
        windowX = nx;
        windowY = ny;
        PInvoke.SetWindowPos(Handle, HWND.Null, nx, ny, 0, 0, SET_WINDOW_POS_FLAGS.SWP_NOSIZE | SET_WINDOW_POS_FLAGS.SWP_NOZORDER);
        ocrSidePanel?.MoveOffset(dx, dy);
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
        if (cropDragHandle != ResizeHandle.None && cropDragOriginal is { } origCrop)
        {
            var p = ClampedImage(ToImage(point));
            float minSide = Math.Max(12f, 12f / Math.Max(0.0001f, displayScale));
            float left = origCrop.Left;
            float right = origCrop.Right;
            float top = origCrop.Top;
            float bottom = origCrop.Bottom;
            switch (cropDragHandle)
            {
                case ResizeHandle.TopLeft:
                    left = Math.Min(p.X, right - minSide);
                    top = Math.Min(p.Y, bottom - minSide);
                    break;
                case ResizeHandle.Top:
                    top = Math.Min(p.Y, bottom - minSide);
                    break;
                case ResizeHandle.TopRight:
                    right = Math.Max(p.X, left + minSide);
                    top = Math.Min(p.Y, bottom - minSide);
                    break;
                case ResizeHandle.Right:
                    right = Math.Max(p.X, left + minSide);
                    break;
                case ResizeHandle.BottomRight:
                    right = Math.Max(p.X, left + minSide);
                    bottom = Math.Max(p.Y, top + minSide);
                    break;
                case ResizeHandle.Bottom:
                    bottom = Math.Max(p.Y, top + minSide);
                    break;
                case ResizeHandle.BottomLeft:
                    left = Math.Min(p.X, right - minSide);
                    bottom = Math.Max(p.Y, top + minSide);
                    break;
                case ResizeHandle.Left:
                    left = Math.Min(p.X, right - minSide);
                    break;
            }
            cropRect = RectangleF.FromLTRB(left, top, right, bottom);
            cropChanged = true;
            Render();
            return;
        }
        if (cropMoving && cropDragOriginal is { } moveOrig)
        {
            var p = ClampedImage(ToImage(point));
            float dx = Math.Clamp(p.X - cropMoveStart.X, -moveOrig.Left, source.Width - moveOrig.Right);
            float dy = Math.Clamp(p.Y - cropMoveStart.Y, -moveOrig.Top, source.Height - moveOrig.Bottom);
            cropRect = new RectangleF(moveOrig.X + dx, moveOrig.Y + dy, moveOrig.Width, moveOrig.Height);
            cropChanged = true;
            Render();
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
            RepositionAttachedLabelsForItemAt(resizeIndex);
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
            if (IsAttachableShape(moveOriginal.Kind))
            {
                foreach (var label in annotations)
                {
                    if (label.Kind == AnnotationKind.Text && label.AttachedId == moveOriginal.Id)
                        box = RectangleF.Union(box, BoundingBox(label));
                }
            }
            float minDx = -box.X;
            float maxDx = Math.Max(minDx, source.Width - box.Right);
            dx = Math.Clamp(dx, minDx, maxDx);
            float minDy = -box.Y;
            float maxDy = Math.Max(minDy, source.Height - box.Bottom);
            dy = Math.Clamp(dy, minDy, maxDy);
            annotations[moveIndex] = Translated(moveOriginal, dx, dy);
            RepositionAttachedLabelsForItemAt(moveIndex);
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
        if (ocrMode && !draggingWindow)
        {
            int nextOcr = canvasRect.Contains(point) ? OcrLineIndexAt(point) : -1;
            if (nextOcr != hoverOcrIndex)
            {
                hoverOcrIndex = nextOcr;
                ocrSidePanel?.HighlightFromEditor(nextOcr >= 0 ? nextOcr : null);
            }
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
        if (cropDragHandle != ResizeHandle.None || cropMoving)
        {
            cropDragHandle = ResizeHandle.None;
            cropDragOriginal = null;
            cropMoving = false;
            if (cropChanged)
            {
                cropChanged = false;
                OnCropChanged();
            }
            Render();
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
            if (translationRunning)
            {
                CancelInlineTranslation();
                return;
            }
            if (translationBubbles.Count > 0)
            {
                ClearTranslationBubbles();
                return;
            }
            if (ocrMode)
            {
                ExitOcrMode();
                return;
            }
            if (cropEditing)
            {
                ToggleCropMode();
                return;
            }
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
                case 'C':
                    if (ocrMode && ocrSidePanel?.CopySelectionIfNonEmpty() == true) return;
                    CopyImage();
                    return;
                case 'S': SaveImage(); return;
                case 'T': ToggleOcrMode(); return;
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
        if (ch == 'c') { ToggleCropMode(); return; }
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
        var target = annotations[index];
        undoStack.Add(CloneAnnotations(annotations));
        Guid targetId = target.Id;
        bool isShape = IsAttachableShape(target.Kind);
        Guid shapeId = target.Id;
        annotations.RemoveAll(a => a.Id == targetId || (isShape && (a.Id == shapeId || a.AttachedId == shapeId)));
        selectedIndex = -1;
        Render();
    }

    void StartMove(int index, PointF point, int? selectionOverride = null)
    {
        PInvoke.SetCapture(Handle);
        selectedIndex = selectionOverride ?? index;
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
            if (copy.MaxWidth > 0) copy.MaxWidth *= actual;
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

    // ---------- attached label helpers & context menu ----------

    static bool IsAttachableShape(AnnotationKind kind) => kind is AnnotationKind.Rectangle or AnnotationKind.Ellipse;

    int FindShapeIndex(Guid id)
    {
        for (int i = 0; i < annotations.Count; i++)
            if (annotations[i].Id == id && IsAttachableShape(annotations[i].Kind)) return i;
        return -1;
    }

    int FindAnnotationIndexById(Guid id)
    {
        for (int i = 0; i < annotations.Count; i++)
            if (annotations[i].Id == id) return i;
        return -1;
    }

    int AttachedLabelIndexForShape(Guid shapeId)
    {
        for (int i = 0; i < annotations.Count; i++)
            if (annotations[i].Kind == AnnotationKind.Text && annotations[i].AttachedId == shapeId) return i;
        return -1;
    }

    (PointF Origin, SizeF Size, float MaxWidth, RectangleF BadgeRect) AttachedPlacement(string text, float fontPx, LabelAnchor anchor, RectangleF box, float boxLineWidth, float scale)
    {
        scale = Math.Max(0.0001f, scale);
        float padX = Math.Max(2f, fontPx * 0.42f);
        float padY = Math.Max(1f, fontPx * 0.2f);
        float maxW = anchor == LabelAnchor.Inside
            ? Math.Min(Math.Max(1f, source.Width - 2 * padX), Math.Max(24f / scale, box.Width - 2 * padX - 12f / scale))
            : Math.Min(Math.Max(1f, source.Width - 2 * padX), Math.Max(box.Width - 2 * padX, 96f / scale));
        string sample = string.IsNullOrWhiteSpace(text) ? "输入文字" : text;
        var size = MeasureText(sample, fontPx, maxW, false);
        float badgeW = size.Width + padX * 2f;
        float badgeH = size.Height + padY * 2f;
        float badgeLeft = box.Left - boxLineWidth / 2f;
        float badgeTop = anchor switch
        {
            // 置于上框线正上方外侧、左端与左框线外缘对齐；0.5px 轻贴外缘相连，不骑线不进框
            LabelAnchor.Top => box.Top - boxLineWidth / 2f + 0.5f - badgeH,
            LabelAnchor.Bottom => box.Bottom + boxLineWidth / 2f - 0.5f,
            _ => box.Top + (box.Height - badgeH) / 2f,
        };
        if (anchor == LabelAnchor.Inside)
            badgeLeft = box.Left + (box.Width - badgeW) / 2f;
        float bx = Math.Clamp(badgeLeft, 0f, Math.Max(0f, source.Width - badgeW));
        float by = Math.Clamp(badgeTop, 0f, Math.Max(0f, source.Height - badgeH));
        var badgeRect = RectangleF.FromLTRB(bx, by, bx + badgeW, by + badgeH);
        return (new PointF(bx + padX, by + padY), size, maxW, badgeRect);
    }

    void RepositionSingleAttachedLabelAt(int index)
    {
        if (index < 0 || index >= annotations.Count) return;
        var label = annotations[index];
        if (label.Kind != AnnotationKind.Text || label.AttachedId is not { } aid) return;
        int sIdx = FindShapeIndex(aid);
        if (sIdx < 0) return;
        var shape = annotations[sIdx];
        var box = RectBetween(shape.Start, shape.End);
        var placement = AttachedPlacement(label.Text, label.FontSize, label.Anchor, box, shape.LineWidth, Math.Max(0.0001f, displayScale));
        annotations[index].Start = placement.Origin;
        annotations[index].End = placement.Origin;
        annotations[index].MaxWidth = placement.MaxWidth;
    }

    void RepositionAttachedLabelsForItemAt(int index)
    {
        if (index < 0 || index >= annotations.Count) return;
        if (annotations[index].Kind == AnnotationKind.Text)
        {
            RepositionSingleAttachedLabelAt(index);
            return;
        }
        if (!IsAttachableShape(annotations[index].Kind)) return;
        var shape = annotations[index];
        var box = RectBetween(shape.Start, shape.End);
        float scale = Math.Max(0.0001f, displayScale);
        for (int i = 0; i < annotations.Count; i++)
        {
            var label = annotations[i];
            if (label.Kind != AnnotationKind.Text || label.AttachedId != shape.Id) continue;
            var placement = AttachedPlacement(label.Text, label.FontSize, label.Anchor, box, shape.LineWidth, scale);
            annotations[i].Start = placement.Origin;
            annotations[i].End = placement.Origin;
            annotations[i].MaxWidth = placement.MaxWidth;
        }
    }

    void BeginAttachedLabel(int shapeIndex)
    {
        CommitText();
        if (shapeIndex < 0 || shapeIndex >= annotations.Count || !IsAttachableShape(annotations[shapeIndex].Kind)) return;
        var shape = annotations[shapeIndex];
        int existing = AttachedLabelIndexForShape(shape.Id);
        if (existing >= 0)
        {
            BeginEditingText(existing);
            return;
        }
        float scale = Math.Max(0.0001f, displayScale);
        float fontPx = currentTextViewSize / scale;
        var box = RectBetween(shape.Start, shape.End);
        var placement = AttachedPlacement("", fontPx, LabelAnchor.Top, box, shape.LineWidth, scale);
        OpenTextEditor(
            placement.Origin,
            "",
            fontPx,
            currentTextViewSize,
            shape.Color,
            -1,
            shape.Id,
            LabelAnchor.Top);
    }

    void RefreshActiveEditBrush()
    {
        DisposeActiveEditBrush();
        if (activeTextShapeId != null)
        {
            var c = activeTextColor;
            uint bgr = (uint)(c.R | (c.G << 8) | (c.B << 16));
            activeEditBrush = PInvoke.CreateSolidBrush(new COLORREF(bgr));
        }
    }

    void DisposeActiveEditBrush()
    {
        if (!activeEditBrush.IsNull)
        {
            PInvoke.DeleteObject(activeEditBrush);
            activeEditBrush = default;
        }
    }

    void CycleActiveTextAnchor()
    {
        activeTextAnchor = activeTextAnchor.Next();
        RelayoutTextEditor();
        if (activeEdit != default) PInvoke.SetFocus(activeEdit);
    }

    void SetLabelAnchorById(Guid labelId, LabelAnchor anchor)
    {
        int index = FindAnnotationIndexById(labelId);
        if (index < 0 || annotations[index].Kind != AnnotationKind.Text || annotations[index].Anchor == anchor) return;
        undoStack.Add(CloneAnnotations(annotations));
        annotations[index].Anchor = anchor;
        RepositionSingleAttachedLabelAt(index);
        Render();
    }

    void DetachLabelById(Guid labelId)
    {
        int index = FindAnnotationIndexById(labelId);
        if (index < 0 || annotations[index].AttachedId == null) return;
        undoStack.Add(CloneAnnotations(annotations));
        annotations[index].AttachedId = null;
        Render();
    }

    void DeleteOnlyAnnotationById(Guid id)
    {
        int index = FindAnnotationIndexById(id);
        if (index < 0) return;
        undoStack.Add(CloneAnnotations(annotations));
        annotations.RemoveAt(index);
        selectedIndex = -1;
        Render();
    }

    void DeleteWithDependentsById(Guid id)
    {
        int index = FindAnnotationIndexById(id);
        if (index < 0) return;
        var target = annotations[index];
        bool isShape = IsAttachableShape(target.Kind);
        Guid shapeId = target.Id;
        undoStack.Add(CloneAnnotations(annotations));
        annotations.RemoveAll(a => a.Id == id || (isShape && (a.Id == shapeId || a.AttachedId == shapeId)));
        selectedIndex = -1;
        Render();
    }

    void AttachTextToNearestShape(Guid textId)
    {
        int index = FindAnnotationIndexById(textId);
        if (index < 0 || annotations[index].Kind != AnnotationKind.Text || annotations[index].AttachedId != null) return;
        var textBox = BoundingBox(annotations[index]);
        float cx = textBox.X + textBox.Width / 2f;
        float cy = textBox.Y + textBox.Height / 2f;
        int bestIdx = -1;
        float bestDist = float.MaxValue;
        for (int i = 0; i < annotations.Count; i++)
        {
            if (!IsAttachableShape(annotations[i].Kind)) continue;
            var r = RectBetween(annotations[i].Start, annotations[i].End);
            float dx = Math.Max(Math.Max(r.Left - cx, 0f), cx - r.Right);
            float dy = Math.Max(Math.Max(r.Top - cy, 0f), cy - r.Bottom);
            float d = MathF.Sqrt(dx * dx + dy * dy);
            if (d < bestDist)
            {
                bestDist = d;
                bestIdx = i;
            }
        }
        if (bestIdx < 0) return;
        var shape = annotations[bestIdx];
        var box = RectBetween(shape.Start, shape.End);
        LabelAnchor anchor;
        if (cx >= box.Left && cx <= box.Right && cy >= box.Top && cy <= box.Bottom)
            anchor = LabelAnchor.Inside;
        else if (cy <= box.Top + box.Height / 2f)
            anchor = LabelAnchor.Top;
        else
            anchor = LabelAnchor.Bottom;

        undoStack.Add(CloneAnnotations(annotations));
        for (int j = 0; j < annotations.Count; j++)
        {
            if (j != index && annotations[j].AttachedId == shape.Id)
                annotations[j].AttachedId = null;
        }
        annotations[index].AttachedId = shape.Id;
        annotations[index].Anchor = anchor;
        RepositionSingleAttachedLabelAt(index);
        selectedIndex = index;
        Render();
    }

    unsafe static void AppendCtxItem(HMENU menu, string title, nuint id, bool checkedItem = false)
    {
        var flags = MENU_ITEM_FLAGS.MF_STRING | (checkedItem ? MENU_ITEM_FLAGS.MF_CHECKED : 0);
        fixed (char* text = title) PInvoke.AppendMenu(menu, flags, id, text);
    }

    unsafe void ShowAnnotationContextMenu(int index, PointF point)
    {
        if (index < 0 || index >= annotations.Count) return;
        var item = annotations[index];
        Guid targetId = item.Id;
        var menu = PInvoke.CreatePopupMenu();

        if (IsAttachableShape(item.Kind))
        {
            int labelIdx = AttachedLabelIndexForShape(item.Id);
            if (labelIdx >= 0)
            {
                var label = annotations[labelIdx];
                AppendCtxItem(menu, "编辑依附说明", 500);
                var posMenu = PInvoke.CreatePopupMenu();
                foreach (var anchor in new[] { LabelAnchor.Top, LabelAnchor.Inside, LabelAnchor.Bottom })
                    AppendCtxItem(posMenu, anchor.Title(), 510 + (nuint)(int)anchor, label.Anchor == anchor);
                fixed (char* subTitle = "依附说明位置")
                    PInvoke.AppendMenu(menu, MENU_ITEM_FLAGS.MF_POPUP, unchecked((nuint)(long)(IntPtr)posMenu), subTitle);
                AppendCtxItem(menu, "说明转为独立文字", 501);
                AppendCtxItem(menu, "删除依附说明", 502);
            }
            else
            {
                AppendCtxItem(menu, "添加依附说明（双击框线也可以）", 500);
            }
            PInvoke.AppendMenu(menu, MENU_ITEM_FLAGS.MF_SEPARATOR, 0, default(PCWSTR));
            AppendCtxItem(menu, labelIdx >= 0 ? "删除框线及其依附说明" : "删除框线", 503);
        }
        else if (item.Kind == AnnotationKind.Text)
        {
            if (item.AttachedId != null)
            {
                AppendCtxItem(menu, "编辑依附说明", 500);
                var posMenu = PInvoke.CreatePopupMenu();
                foreach (var anchor in new[] { LabelAnchor.Top, LabelAnchor.Inside, LabelAnchor.Bottom })
                    AppendCtxItem(posMenu, anchor.Title(), 510 + (nuint)(int)anchor, item.Anchor == anchor);
                fixed (char* subTitle = "依附位置")
                    PInvoke.AppendMenu(menu, MENU_ITEM_FLAGS.MF_POPUP, unchecked((nuint)(long)(IntPtr)posMenu), subTitle);
                AppendCtxItem(menu, "解除依附，转为独立文字", 501);
            }
            else
            {
                AppendCtxItem(menu, "编辑文字", 500);
                if (annotations.Any(a => IsAttachableShape(a.Kind)))
                    AppendCtxItem(menu, "依附到最近的框线", 504);
            }
            PInvoke.AppendMenu(menu, MENU_ITEM_FLAGS.MF_SEPARATOR, 0, default(PCWSTR));
            AppendCtxItem(menu, item.AttachedId != null ? "删除依附说明" : "删除文字", 502);
        }
        else
        {
            AppendCtxItem(menu, "删除标注", 503);
        }

        int sx = windowX + (int)point.X;
        int sy = windowY + (int)point.Y;
        PInvoke.SetForegroundWindow(Handle);
        int cmd = PInvoke.TrackPopupMenuEx(menu, 0x0100, sx, sy, Handle, null);
        PInvoke.DestroyMenu(menu);

        if (cmd == 0) return;
        int idx = FindAnnotationIndexById(targetId);
        switch (cmd)
        {
            case 500:
                if (idx < 0) return;
                if (IsAttachableShape(annotations[idx].Kind)) BeginAttachedLabel(idx);
                else BeginEditingText(idx);
                return;
            case 501:
                DetachLabelById(targetId);
                return;
            case 502:
                DeleteOnlyAnnotationById(targetId);
                return;
            case 503:
                DeleteWithDependentsById(targetId);
                return;
            case 504:
                AttachTextToNearestShape(targetId);
                return;
            case 510:
                SetLabelAnchorById(ResolveLabelIdForAnchor(targetId, idx), LabelAnchor.Top);
                return;
            case 511:
                SetLabelAnchorById(ResolveLabelIdForAnchor(targetId, idx), LabelAnchor.Inside);
                return;
            case 512:
                SetLabelAnchorById(ResolveLabelIdForAnchor(targetId, idx), LabelAnchor.Bottom);
                return;
        }
    }

    Guid ResolveLabelIdForAnchor(Guid targetId, int idx)
    {
        if (idx >= 0 && annotations[idx].Kind == AnnotationKind.Text) return targetId;
        if (idx >= 0)
        {
            int labelIdx = AttachedLabelIndexForShape(targetId);
            if (labelIdx >= 0) return annotations[labelIdx].Id;
        }
        return Guid.Empty;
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
        float scale = Math.Max(0.0001f, displayScale);
        if (annotation.AttachedId is { } aid)
        {
            int sIdx = FindShapeIndex(aid);
            if (sIdx >= 0)
            {
                var shape = annotations[sIdx];
                var box = RectBetween(shape.Start, shape.End);
                var placement = AttachedPlacement(annotation.Text, annotation.FontSize, annotation.Anchor, box, shape.LineWidth, scale);
                OpenTextEditor(
                    placement.Origin,
                    annotation.Text,
                    annotation.FontSize,
                    Math.Max(10f, annotation.FontSize * scale),
                    annotation.Color,
                    index,
                    aid,
                    annotation.Anchor);
                return;
            }
        }
        OpenTextEditor(
            annotation.Start,
            annotation.Text,
            annotation.FontSize,
            Math.Max(10f, annotation.FontSize * displayScale),
            annotation.Color,
            index);
    }

    void OpenTextEditor(PointF anchor, string initial, float fontPx, float fontViewSize, Color color, int editingIndex, Guid? attachedShapeId = null, LabelAnchor labelAnchor = LabelAnchor.Top)
    {
        float scale = Math.Max(0.0001f, displayScale);
        var view = ToView(anchor);
        int clampedViewX = attachedShapeId.HasValue
            ? (int)MathF.Round(view.X)
            : Math.Clamp((int)MathF.Round(view.X), 4, Math.Max(4, panelW - 76));
        textAnchor = attachedShapeId.HasValue
            ? anchor
            : new PointF((clampedViewX - imageOrigin.X) / scale, anchor.Y);
        textCommitAnchor = textAnchor;
        textMaxWidthPx = 0;
        textFontPx = fontPx;
        activeTextColor = color;
        editingTextIndex = editingIndex;
        activeTextShapeId = attachedShapeId;
        activeTextAnchor = labelAnchor;
        activeTextFontViewSize = fontViewSize;
        int sx = windowX + clampedViewX;
        int sy = windowY + (int)MathF.Round(view.Y);
        int width = Math.Max(80, panelW - clampedViewX - 8);
        int height = Math.Max(26, (int)MathF.Ceiling(fontViewSize * 1.4f));
        // 多行无横向滚动，配合动态加宽与自动折行避免前半段隐藏
        var style = WINDOW_STYLE.WS_POPUP | WINDOW_STYLE.WS_VISIBLE | (WINDOW_STYLE)0x0004u | WINDOW_STYLE.WS_BORDER;
        var edit = Program.CreateRawWindow(
            WINDOW_EX_STYLE.WS_EX_TOPMOST | WINDOW_EX_STYLE.WS_EX_TOOLWINDOW,
            "EDIT",
            "",
            style,
            sx, sy, width, height,
            Handle);
        if (edit.IsNull)
        {
            activeTextShapeId = null;
            return;
        }
        PInvoke.ReleaseCapture();
        moveIndex = -1;
        moveOriginal = null;
        moveSnapshot = null;
        moveChanged = false;
        resizeIndex = -1;
        resizeOriginal = null;
        resizeSnapshot = null;
        resizeChanged = false;
        pendingTextEditIndex = -1;
        draft = null;
        activeEdit = edit;
        RefreshActiveEditBrush();
        if (activeTextShapeId != null)
        {
            int padView = Math.Max(4, (int)MathF.Round(Math.Max(2f, textFontPx * 0.42f) * scale));
            int marginLParam = (padView & 0xFFFF) | ((padView & 0xFFFF) << 16);
            PInvoke.SendMessage(edit, EmSetMargins, new WPARAM(3), new LPARAM((nint)marginLParam));
        }
        else
        {
            PInvoke.SendMessage(edit, EmSetMargins, new WPARAM(3), 0);
        }
        if (!string.IsNullOrEmpty(initial))
        {
            PInvoke.SetWindowText(edit, initial.Replace("\r\n", "\n").Replace("\n", "\r\n"));
        }
        try
        {
            var font = PInvoke.CreateFont(
                -(int)MathF.Round(fontViewSize), 0, 0, 0, attachedShapeId != null ? 400 : 600, 0, 0, 0, 1, 0, 0, 0, 0, "Microsoft YaHei UI");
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
        RelayoutTextEditor();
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

    void RelayoutTextEditor()
    {
        if (activeEdit == default) return;
        float scale = Math.Max(0.0001f, displayScale);
        Span<char> attachedBuffer = stackalloc char[1024];
        if (activeTextShapeId is { } activeShapeId)
        {
            int sIdx = FindShapeIndex(activeShapeId);
            if (sIdx >= 0)
            {
                var shape = annotations[sIdx];
                var box = RectBetween(shape.Start, shape.End);
                int tLen = PInvoke.GetWindowText(activeEdit, attachedBuffer);
                string activeText = tLen > 0 ? new string(attachedBuffer[..Math.Min(tLen, attachedBuffer.Length)]).Replace("\r\n", "\n") : "";
                var placement = AttachedPlacement(activeText, textFontPx, activeTextAnchor, box, shape.LineWidth, scale);
                textMaxWidthPx = placement.MaxWidth;
                textCommitAnchor = placement.Origin;
                var attachedView = ToView(placement.BadgeRect.Location);
                int aw = Math.Max(40, (int)MathF.Ceiling(placement.BadgeRect.Width * scale));
                int ah = Math.Max(26, (int)MathF.Ceiling(placement.BadgeRect.Height * scale));
                float padXImage = Math.Max(2f, textFontPx * 0.42f);
                int padViewPx = Math.Max(4, (int)MathF.Round(padXImage * scale));
                int marginLParam = (padViewPx & 0xFFFF) | ((padViewPx & 0xFFFF) << 16);
                PInvoke.SendMessage(activeEdit, EmSetMargins, new WPARAM(3), new LPARAM((nint)marginLParam));
                PInvoke.MoveWindow(activeEdit, windowX + (int)MathF.Round(attachedView.X), windowY + (int)MathF.Round(attachedView.Y), aw, ah, true);
                RefreshActiveEditBrush();
                return;
            }
        }
        float fontView = activeTextFontViewSize > 0 ? activeTextFontViewSize : TextFontView;
        var view = ToView(textAnchor);
        int viewX = (int)MathF.Round(view.X);
        int viewY = (int)MathF.Round(view.Y);
        int availableW = Math.Max(70, panelW - viewX - 8);
        Span<char> buffer = stackalloc char[1024];
        int len = PInvoke.GetWindowText(activeEdit, buffer);
        string text = len > 0 ? new string(buffer[..Math.Min(len, buffer.Length)]).Replace("\r\n", "\n") : "";
        var unwrapped = MeasureText(string.IsNullOrEmpty(text) ? "输入文字" : text, fontView, 0);
        int minW = Math.Max(80, (int)MathF.Ceiling(MeasureText("输入文字", fontView, 0).Width) + 12);
        int w;
        int h;
        if (unwrapped.Width + 12 <= availableW)
        {
            textMaxWidthPx = 0;
            w = Math.Max(minW, (int)MathF.Ceiling(unwrapped.Width) + 12);
            h = Math.Max(26, (int)MathF.Ceiling(unwrapped.Height) + 6);
        }
        else
        {
            textMaxWidthPx = availableW / scale;
            var wrapped = MeasureText(text, fontView, availableW);
            w = availableW;
            h = Math.Max(26, (int)MathF.Ceiling(wrapped.Height) + 6);
        }
        int maxY = Math.Max(2, (int)canvasRect.Bottom - h);
        int clampedY = Math.Min(viewY, maxY);
        textCommitAnchor = new PointF((viewX - imageOrigin.X) / scale, (clampedY - imageOrigin.Y) / scale);
        PInvoke.MoveWindow(activeEdit, windowX + viewX, windowY + clampedY, w, h, true);
    }

    static LRESULT EditWndProc(HWND hwnd, uint msg, WPARAM wParam, LPARAM lParam)
    {
        if (editOwners.TryGetValue(hwnd, out var owner))
        {
            if (msg == WmKeyDown)
            {
                int vk = (int)wParam.Value;
                bool shift = (PInvoke.GetKeyState(VkShift) & 0x8000) != 0;
                if (vk == VkTab && owner.activeTextShapeId != null)
                {
                    owner.CycleActiveTextAnchor();
                    return default;
                }
                if (vk == VkReturn && !shift)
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
            if (msg == WmChar && (int)wParam.Value == VkReturn && (PInvoke.GetKeyState(VkShift) & 0x8000) == 0)
            {
                return default;
            }
            if (msg is WmKeyUp or WmChar or WmPaste)
            {
                PInvoke.PostMessage(owner.Handle, WmResizeEdit, 0, 0);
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
        string text = len > 0 ? new string(buffer[..Math.Min(len, buffer.Length)]).Replace("\r\n", "\n") : "";
        bool isEmpty = string.IsNullOrWhiteSpace(text);
        float maxW = textMaxWidthPx;
        textMaxWidthPx = 0;
        int editingIndex = editingTextIndex;
        editingTextIndex = -1;
        var committedShapeId = activeTextShapeId;
        var committedAnchor = activeTextAnchor;
        activeTextShapeId = null;
        activeTextAnchor = LabelAnchor.Top;
        editOwners.Remove(edit);
        PInvoke.DestroyWindow(edit);
        editOriginals.Remove(edit);
        DisposeActiveEditBrush();
        activeEditFont?.Dispose();
        activeEditFont = null;
        if (editingIndex >= 0 && editingIndex < annotations.Count)
        {
            var original = annotations[editingIndex];
            if (isEmpty)
            {
                undoStack.Add(CloneAnnotations(annotations));
                annotations.RemoveAt(editingIndex);
                if (selectedIndex == editingIndex || selectedIndex >= annotations.Count)
                    selectedIndex = -1;
            }
            else if (committedShapeId is { } editShapeId && FindShapeIndex(editShapeId) is int sIdx && sIdx >= 0 && sIdx != editingIndex)
            {
                var shape = annotations[sIdx];
                var box = RectBetween(shape.Start, shape.End);
                var placement = AttachedPlacement(text, textFontPx, committedAnchor, box, shape.LineWidth, Math.Max(0.0001f, displayScale));
                if (text != original.Text
                    || activeTextColor.ToArgb() != original.Color.ToArgb()
                    || MathF.Abs(textFontPx - original.FontSize) > 0.001f
                    || original.Anchor != committedAnchor
                    || MathF.Abs(placement.Origin.X - original.Start.X) > 0.1f
                    || MathF.Abs(placement.Origin.Y - original.Start.Y) > 0.1f)
                {
                    undoStack.Add(CloneAnnotations(annotations));
                    annotations[editingIndex].Text = text;
                    annotations[editingIndex].Color = activeTextColor;
                    annotations[editingIndex].FontSize = textFontPx;
                    annotations[editingIndex].MaxWidth = placement.MaxWidth;
                    annotations[editingIndex].Start = placement.Origin;
                    annotations[editingIndex].End = placement.Origin;
                    annotations[editingIndex].Anchor = committedAnchor;
                    annotations[editingIndex].AttachedId = editShapeId;
                    selectedIndex = editingIndex;
                }
            }
            else if (text != original.Text
                || activeTextColor.ToArgb() != original.Color.ToArgb()
                || MathF.Abs(textFontPx - original.FontSize) > 0.001f
                || MathF.Abs(maxW - original.MaxWidth) > 0.5f
                || MathF.Abs(textCommitAnchor.X - original.Start.X) > 0.1f
                || MathF.Abs(textCommitAnchor.Y - original.Start.Y) > 0.1f)
            {
                undoStack.Add(CloneAnnotations(annotations));
                annotations[editingIndex].Text = text;
                annotations[editingIndex].Color = activeTextColor;
                annotations[editingIndex].FontSize = textFontPx;
                annotations[editingIndex].MaxWidth = maxW;
                annotations[editingIndex].Start = textCommitAnchor;
                annotations[editingIndex].End = textCommitAnchor;
            }
        }
        else if (!isEmpty && committedShapeId is { } newShapeId && FindShapeIndex(newShapeId) is int newSIdx && newSIdx >= 0)
        {
            var shape = annotations[newSIdx];
            var box = RectBetween(shape.Start, shape.End);
            var placement = AttachedPlacement(text, textFontPx, committedAnchor, box, shape.LineWidth, Math.Max(0.0001f, displayScale));
            undoStack.Add(CloneAnnotations(annotations));
            int existingIdx = AttachedLabelIndexForShape(newShapeId);
            if (existingIdx >= 0)
            {
                annotations[existingIdx].Text = text;
                annotations[existingIdx].Color = activeTextColor;
                annotations[existingIdx].FontSize = textFontPx;
                annotations[existingIdx].MaxWidth = placement.MaxWidth;
                annotations[existingIdx].Start = placement.Origin;
                annotations[existingIdx].End = placement.Origin;
                annotations[existingIdx].Anchor = committedAnchor;
                selectedIndex = existingIdx;
            }
            else
            {
                annotations.Add(new Annotation
                {
                    Kind = AnnotationKind.Text,
                    Color = activeTextColor,
                    LineWidth = Math.Max(1f, textFontPx * 0.12f),
                    Start = placement.Origin,
                    End = placement.Origin,
                    Text = text,
                    FontSize = textFontPx,
                    MaxWidth = placement.MaxWidth,
                    AttachedId = newShapeId,
                    Anchor = committedAnchor,
                });
                selectedIndex = annotations.Count - 1;
            }
        }
        else if (!isEmpty)
        {
            undoStack.Add(CloneAnnotations(annotations));
            annotations.Add(new Annotation
            {
                Kind = AnnotationKind.Text,
                Color = activeTextColor,
                LineWidth = Math.Max(1f, textFontPx * 0.12f),
                Start = textCommitAnchor,
                End = textCommitAnchor,
                Text = text,
                FontSize = textFontPx,
                MaxWidth = maxW,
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
        activeTextShapeId = null;
        activeTextAnchor = LabelAnchor.Top;
        editOwners.Remove(edit);
        PInvoke.DestroyWindow(edit);
        editOriginals.Remove(edit);
        DisposeActiveEditBrush();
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
        using (var g = Graphics.FromImage(output))
        {
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;
            g.DrawImage(source, 0, 0, source.Width, source.Height);
            foreach (var annotation in annotations)
                DrawAnnotation(g, annotation, 1f, PointF.Empty);
        }
        if (cropRect is { } crop)
        {
            var r = RoundedCropRect(crop);
            if (r.Width >= 1 && r.Height >= 1 && (r.Width < output.Width || r.Height < output.Height))
            {
                var cropped = output.Clone(r, PixelFormat.Format32bppArgb);
                output.Dispose();
                return cropped;
            }
        }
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
        ocrCts?.Cancel();
        translationCts?.Cancel();
        CancelText();
        if (!Handle.IsNull)
            PInvoke.DestroyWindow(Handle);
    }

    // ---------- palette menu ----------

    unsafe void ShowPaletteMenu()
    {
        var menu = PInvoke.CreatePopupMenu();
        for (int i = 0; i < Palette.Length; i++)
        {
            var flags = MENU_ITEM_FLAGS.MF_STRING | (SameColor(Palette[i], currentColor) ? MENU_ITEM_FLAGS.MF_CHECKED : 0);
            fixed (char* txt = PaletteNames[i])
            {
                PInvoke.AppendMenu(menu, flags, (nuint)(10 + i), txt);
            }
        }
        PInvoke.AppendMenu(menu, MENU_ITEM_FLAGS.MF_SEPARATOR, 0, default(PCWSTR));
        fixed (char* customTxt = "自定义颜色…")
        {
            PInvoke.AppendMenu(menu, MENU_ITEM_FLAGS.MF_STRING, 99, customTxt);
        }

        var pt = new Point(windowX + (int)(barX + 226), windowY + (int)(barY + BarHeight));
        PInvoke.SetForegroundWindow(Handle);
        int cmd = PInvoke.TrackPopupMenuEx(menu, 0x0100, pt.X, pt.Y, Handle, null);
        PInvoke.DestroyMenu(menu);

        if (cmd >= 10 && cmd < 10 + Palette.Length)
        {
            currentColor = Palette[cmd - 10];
            Render();
        }
        else if (cmd == 99)
        {
            var picked = PickColor(Handle, currentColor);
            PInvoke.SetForegroundWindow(Handle);
            PInvoke.SetFocus(Handle);
            if (picked.HasValue)
            {
                currentColor = picked.Value;
                Render();
            }
        }
    }

    // ---------- OCR overlay & selection ----------

    RectangleF OcrViewRect(OcrLine line)
    {
        float imgW = source.Width * displayScale;
        float imgH = source.Height * displayScale;
        return new RectangleF(
            imageOrigin.X + line.Box.Left * imgW,
            imageOrigin.Y + line.Box.Top * imgH,
            line.Box.Width * imgW,
            line.Box.Height * imgH);
    }

    int OcrLineIndexAt(PointF point)
    {
        int best = -1;
        float bestArea = float.MaxValue;
        for (int i = 0; i < ocrLines.Count; i++)
        {
            var r = OcrViewRect(ocrLines[i]);
            r.Inflate(3, 2);
            if (r.Contains(point))
            {
                float area = Math.Max(1f, r.Width * r.Height);
                if (area < bestArea)
                {
                    bestArea = area;
                    best = i;
                }
            }
        }
        return best;
    }

    (Bitmap Image, RectangleF? Crop) PrepareOcrInput()
    {
        if (cropRect is { } crop)
        {
            var r = RoundedCropRect(crop);
            if (r.Width >= 2 && r.Height >= 2 && (r.Width < source.Width || r.Height < source.Height))
                return (source.Clone(r, PixelFormat.Format32bppArgb), new RectangleF(r.X, r.Y, r.Width, r.Height));
        }
        return (CaptureItem.CloneBitmap(source), null);
    }

    List<OcrLine> RemapOcrLines(List<OcrLine> lines, RectangleF? crop)
    {
        if (crop is not { } c) return lines;
        float fullW = Math.Max(1f, source.Width);
        float fullH = Math.Max(1f, source.Height);
        var mapped = new List<OcrLine>(lines.Count);
        foreach (var line in lines)
        {
            var box = new RectangleF(
                (c.X + line.Box.Left * c.Width) / fullW,
                (c.Y + line.Box.Top * c.Height) / fullH,
                line.Box.Width * c.Width / fullW,
                line.Box.Height * c.Height / fullH);
            mapped.Add(new OcrLine(line.Text, box));
        }
        return mapped;
    }

    void ToggleOcrMode()
    {
        if (ocrMode)
        {
            ExitOcrMode();
            return;
        }
        if (ocrLines.Count > 0)
        {
            OpenOcrMode(ocrLines);
            return;
        }
        if (ocrLoading) return;
        ocrLoading = true;
        Render();
        ocrCts?.Cancel();
        ocrCts = new CancellationTokenSource();
        var ct = ocrCts.Token;
        var (clone, ocrCrop) = PrepareOcrInput();
        _ = Task.Run(async () =>
        {
            try
            {
                var lines = RemapOcrLines(await WinOcr.RecognizeAsync(clone, ct), ocrCrop);
                Program.RunOnUi(() =>
                {
                    if (Current != this) return;
                    ocrLoading = false;
                    if (lines.Count == 0)
                    {
                        PInvoke.MessageBox(Handle, "没有在截图中识别出文字。", "识别文字", MESSAGEBOX_STYLE.MB_OK | MESSAGEBOX_STYLE.MB_ICONINFORMATION);
                        Render();
                        return;
                    }
                    ocrLines = lines;
                    OpenOcrMode(lines);
                });
            }
            catch (OperationCanceledException)
            {
            }
            catch (Exception ex)
            {
                Program.RunOnUi(() =>
                {
                    if (Current != this) return;
                    ocrLoading = false;
                    Render();
                    PInvoke.MessageBox(Handle, "识别失败：" + ex.Message, "识别文字", MESSAGEBOX_STYLE.MB_OK | MESSAGEBOX_STYLE.MB_ICONERROR);
                });
            }
            finally
            {
                clone.Dispose();
            }
        });
    }

    void OpenOcrMode(List<OcrLine> lines)
    {
        ocrSelected.Clear();
        ocrHovered.Clear();
        hoverOcrIndex = -1;
        ocrMode = true;
        tool = null;
        selectedIndex = -1;
        ShowOcrSidePanel(lines);
        Render();
    }

    void ShowOcrSidePanel(List<OcrLine> lines)
    {
        CloseOcrSidePanel();
        var doc = WinOcr.FormattedDocument(lines);
        var sideRect = PreferredOcrSideRect();
        ocrSidePanel = new OcrSidePanelWindow(
            doc,
            lines.Count,
            sideRect,
            onClose: () => { if (Current == this) ExitOcrMode(); },
            onHighlight: (sel, hov) =>
            {
                if (Current != this || !ocrMode) return;
                ocrSelected = new HashSet<int>(sel);
                ocrHovered = new HashSet<int>(hov);
                Render();
            });
    }

    void CloseOcrSidePanel()
    {
        if (ocrSidePanel == null) return;
        var side = ocrSidePanel;
        ocrSidePanel = null;
        side.Close();
    }

    Rectangle PreferredOcrSideRect()
    {
        var work = ScreenOf(new Point(windowX + panelW / 2, windowY + panelH / 2)).work;
        int w = Math.Clamp((int)MathF.Round((work.Width - 48) * 0.34f), 300, 380);
        int h = Math.Clamp((int)MathF.Round(canvasRect.Height), 280, Math.Max(280, work.Height - 40));
        const int gap = 10;

        int x;
        if (windowX + panelW + gap + w <= work.Right - 8)
        {
            x = windowX + panelW + gap;
        }
        else if (windowX - gap - w >= work.Left + 8)
        {
            x = windowX - gap - w;
        }
        else if (!fullScreen && panelW + gap + w <= work.Width - 16)
        {
            int shiftedX = Math.Max(work.Left + 8, work.Right - w - gap - panelW - 8);
            windowX = shiftedX;
            PInvoke.SetWindowPos(Handle, HWND.Null, windowX, windowY, 0, 0, SET_WINDOW_POS_FLAGS.SWP_NOSIZE | SET_WINDOW_POS_FLAGS.SWP_NOZORDER);
            x = windowX + panelW + gap;
        }
        else
        {
            x = work.Right - w - 16;
        }

        int y = Math.Clamp(windowY + (int)canvasRect.Y, work.Top + 8, Math.Max(work.Top + 8, work.Bottom - h - 8));
        return new Rectangle(x, y, w, h);
    }

    void ExitOcrMode()
    {
        CloseOcrSidePanel();
        ocrMode = false;
        ocrSelected.Clear();
        ocrHovered.Clear();
        hoverOcrIndex = -1;
        Render();
    }

    void DrawOcrOverlay(Graphics g)
    {
        var state = g.Save();
        g.SetClip(canvasRect);
        for (int i = 0; i < ocrLines.Count; i++)
        {
            bool sel = ocrSelected.Contains(i);
            bool hov = ocrHovered.Contains(i) || hoverOcrIndex == i;
            if (!sel && !hov) continue;
            var r = OcrViewRect(ocrLines[i]);
            r.Inflate(2, 1.5f);
            if (r.Width <= 1 || r.Height <= 1) continue;
            using var path = RoundRect(r, 4);
            using var fill = new SolidBrush(Color.FromArgb(sel ? 56 : 33, 0, 122, 255));
            using var stroke = new Pen(Color.FromArgb(sel ? 215 : 155, 0, 122, 255), sel ? 1.25f : 1f);
            g.FillPath(fill, path);
            g.DrawPath(stroke, path);
        }
        g.Restore(state);
    }

    // ---------- inline translation & language menu ----------

    unsafe void ShowTranslationLanguageMenu()
    {
        var menu = PInvoke.CreatePopupMenu();
        string[] commonIds = { "zh-Hans", "zh-Hant", "en", "ja", "ko", "fr", "de", "es" };
        bool isAuto = TranslationLanguage.IsAutoTarget;
        var curId = TranslationLanguage.SavedTarget.Id;
        fixed (char* autoTxt = TranslationLanguage.AutoTargetTitle)
        {
            var autoFlags = MENU_ITEM_FLAGS.MF_STRING | (isAuto ? MENU_ITEM_FLAGS.MF_CHECKED : 0);
            PInvoke.AppendMenu(menu, autoFlags, 99, autoTxt);
        }
        PInvoke.AppendMenu(menu, MENU_ITEM_FLAGS.MF_SEPARATOR, 0, default(PCWSTR));
        for (int i = 0; i < commonIds.Length; i++)
        {
            var lang = TranslationLanguage.All.First(l => l.Id == commonIds[i]);
            var flags = MENU_ITEM_FLAGS.MF_STRING | (!isAuto && lang.Id == curId ? MENU_ITEM_FLAGS.MF_CHECKED : 0);
            fixed (char* txt = lang.Title)
            {
                PInvoke.AppendMenu(menu, flags, (nuint)(100 + i), txt);
            }
        }

        var moreMenu = PInvoke.CreatePopupMenu();
        var others = TranslationLanguage.All.Where(l => !commonIds.Contains(l.Id)).ToArray();
        for (int i = 0; i < others.Length; i++)
        {
            var flags = MENU_ITEM_FLAGS.MF_STRING | (!isAuto && others[i].Id == curId ? MENU_ITEM_FLAGS.MF_CHECKED : 0);
            fixed (char* txt = others[i].Title)
            {
                PInvoke.AppendMenu(moreMenu, flags, (nuint)(200 + i), txt);
            }
        }
        fixed (char* moreTxt = "更多语言")
        {
            PInvoke.AppendMenu(menu, MENU_ITEM_FLAGS.MF_POPUP, unchecked((nuint)(long)(IntPtr)moreMenu), moreTxt);
        }
        PInvoke.AppendMenu(menu, MENU_ITEM_FLAGS.MF_SEPARATOR, 0, default(PCWSTR));
        fixed (char* openTxt = "打开翻译面板…")
        {
            PInvoke.AppendMenu(menu, MENU_ITEM_FLAGS.MF_STRING, 999, openTxt);
        }

        float tx = barX + BarWidth - 10 - 30 * 6 - 28;
        var pt = new Point(windowX + (int)tx, windowY + (int)(barY + BarHeight));
        PInvoke.SetForegroundWindow(Handle);
        int cmd = PInvoke.TrackPopupMenuEx(menu, 0x0100, pt.X, pt.Y, Handle, null);
        PInvoke.DestroyMenu(menu);

        if (cmd == 99)
        {
            TranslationLanguage.SavedTargetTitle = TranslationLanguage.AutoTargetTitle;
            TranslationPanelWindow.SyncTargetLanguage();
            RestartInlineTranslation();
        }
        else if (cmd >= 100 && cmd < 100 + commonIds.Length)
        {
            TranslationLanguage.SavedTarget = TranslationLanguage.All.First(l => l.Id == commonIds[cmd - 100]);
            TranslationPanelWindow.SyncTargetLanguage();
            RestartInlineTranslation();
        }
        else if (cmd >= 200 && cmd < 200 + others.Length)
        {
            TranslationLanguage.SavedTarget = others[cmd - 200];
            TranslationPanelWindow.SyncTargetLanguage();
            RestartInlineTranslation();
        }
        else if (cmd == 999)
        {
            TranslationPanelWindow.Show();
        }
    }

    void RestartInlineTranslation()
    {
        if (translationRunning)
        {
            CancelInlineTranslation();
        }
        else if (translationBubbles.Count > 0)
        {
            ClearTranslationBubbles();
        }
        ToggleInlineTranslation();
    }

    void ToggleInlineTranslation()
    {
        if (translationRunning)
        {
            CancelInlineTranslation();
            return;
        }
        if (translationBubbles.Count > 0)
        {
            ClearTranslationBubbles();
            return;
        }
        var backend = TranslationRouter.ActiveBackend();
        if (backend == null)
        {
            var res = PInvoke.MessageBox(
                Handle,
                "可以在「翻译接口」单独配置 DeepL / Azure / Google / 百度 / 有道 / DeepLX / 独立模型，也可以在「AI 接口与整理」配置通用大模型（配置任意一个即可使用翻译）。",
                "需要先配置翻译或 AI 接口",
                MESSAGEBOX_STYLE.MB_OKCANCEL | MESSAGEBOX_STYLE.MB_ICONINFORMATION);
            if (res == MESSAGEBOX_RESULT.IDOK) AiSettingsWindow.Open(0);
            return;
        }

        translationRunning = true;
        Render();
        translationCts?.Cancel();
        translationCts = new CancellationTokenSource();
        var ct = translationCts.Token;
        var chosenLines = ocrMode && ocrSelected.Count > 0
            ? ocrSelected.OrderBy(i => i).Select(i => ocrLines[i]).ToList()
            : null;
        var (clone, ocrCrop) = PrepareOcrInput();

        _ = Task.Run(async () =>
        {
            try
            {
                var lines = chosenLines ?? (ocrLines.Count > 0 ? ocrLines : RemapOcrLines(await WinOcr.RecognizeAsync(clone, ct), ocrCrop));
                ct.ThrowIfCancellationRequested();
                if (lines.Count == 0)
                {
                    Program.RunOnUi(() =>
                    {
                        if (Current != this) return;
                        translationRunning = false;
                        Render();
                        PInvoke.MessageBox(Handle, "没有在截图中识别出可翻译的文字。", "翻译", MESSAGEBOX_STYLE.MB_OK | MESSAGEBOX_STYLE.MB_ICONINFORMATION);
                    });
                    return;
                }
                if (ocrLines.Count == 0)
                {
                    Program.RunOnUi(() => { if (Current == this) ocrLines = lines; });
                }
                var blocks = WinOcr.TextBlocks(lines);
                var target = TranslationLanguage.EffectiveTarget(string.Join("\n", blocks.Select(b => b.Text)));
                var results = new List<TranslationBubble>();
                if (backend.Config != null)
                {
                    var translated = await TranslationClient.TranslateBatchAsync(blocks.Select(b => b.Text).ToList(), null, target, backend.Config, ct);
                    for (int i = 0; i < blocks.Count && i < translated.Count; i++)
                    {
                        if (!string.IsNullOrWhiteSpace(translated[i]))
                            results.Add(new TranslationBubble(blocks[i].Box, translated[i].Trim(), blocks[i].Text));
                    }
                    var snapshot = new List<TranslationBubble>(results);
                    Program.RunOnUi(() =>
                    {
                        if (Current != this || !translationRunning || ct.IsCancellationRequested) return;
                        translationBubbles = snapshot;
                        LayoutTranslationBubbles();
                        Render();
                    });
                }
                else
                {
                    var endpoint = backend.Endpoint!;
                    foreach (var block in blocks)
                    {
                        ct.ThrowIfCancellationRequested();
                        var translated = await AiClient.CompleteAsync(endpoint,
                        [
                            AiMessage.System($"你是专业翻译助手。请把用户提供的文本翻译成{target.Prompt}。只输出译文本身，不要加任何解释或前缀。"),
                            AiMessage.User(AiMessagePart.FromText(block.Text)),
                        ], ct, backend.AllowHttp);
                        results.Add(new TranslationBubble(block.Box, translated.Trim(), block.Text));
                        var snapshot = new List<TranslationBubble>(results);
                        Program.RunOnUi(() =>
                        {
                            if (Current != this || !translationRunning || ct.IsCancellationRequested) return;
                            translationBubbles = snapshot;
                            LayoutTranslationBubbles();
                            Render();
                        });
                    }
                }
                Program.RunOnUi(() =>
                {
                    if (Current != this || ct.IsCancellationRequested) return;
                    translationRunning = false;
                    if (ocrMode) ExitOcrMode();
                    Render();
                });
            }
            catch (OperationCanceledException)
            {
            }
            catch (Exception ex)
            {
                Program.RunOnUi(() =>
                {
                    if (Current != this || ct.IsCancellationRequested) return;
                    translationRunning = false;
                    Render();
                    PInvoke.MessageBox(Handle, "翻译失败：" + ex.Message, "翻译", MESSAGEBOX_STYLE.MB_OK | MESSAGEBOX_STYLE.MB_ICONERROR);
                });
            }
            finally
            {
                clone.Dispose();
            }
        });
    }

    void CancelInlineTranslation()
    {
        translationCts?.Cancel();
        translationCts = null;
        translationRunning = false;
        ClearTranslationBubbles();
    }

    void ClearTranslationBubbles()
    {
        SpeechService.Stop();
        translationBubbles.Clear();
        placedBubbles.Clear();
        CollapseCanvasForTranslations();
        Render();
    }

    void CollapseCanvasForTranslations()
    {
        if (!translationBaseLayout.HasValue) return;
        var b = translationBaseLayout.Value;
        translationBaseLayout = null;
        windowX = b.X;
        windowY = b.Y;
        panelW = b.W;
        panelH = b.H;
        canvasRect = b.Canvas;
        barX = b.BarX;
        barY = b.BarY;
        imageOrigin = b.Origin;
        PInvoke.SetWindowPos(Handle, HWND.Null, windowX, windowY, panelW, panelH, SET_WINDOW_POS_FLAGS.SWP_NOZORDER);
    }

    void LayoutTranslationBubbles()
    {
        placedBubbles.Clear();
        if (translationBubbles.Count == 0) return;

        if (!fullScreen && !translationBaseLayout.HasValue)
        {
            translationBaseLayout = (windowX, windowY, panelW, panelH, canvasRect, barX, barY, imageOrigin);
        }

        float imgW = source.Width * displayScale;
        float imgH = source.Height * displayScale;

        using var tmpBmp = new Bitmap(1, 1);
        using var mg = Graphics.FromImage(tmpBmp);
        using var font = UiFont(12.5f);

        float needTop = 0, needLeft = 0, needRight = 0;
        var desiredRects = new List<(RectangleF Rect, string Text, string SourceText)>();
        foreach (var b in translationBubbles)
        {
            var srcRect = new RectangleF(
                imageOrigin.X + b.Box.Left * imgW,
                imageOrigin.Y + b.Box.Top * imgH,
                b.Box.Width * imgW,
                b.Box.Height * imgH);
            float maxW = Math.Clamp(Math.Max(srcRect.Width + 24, 180), 180, 420);
            var measured = mg.MeasureString(b.Text, font, (int)maxW - 14);
            float bw = Math.Max(srcRect.Width, measured.Width + 16);
            float bh = measured.Height + 10;

            float x = srcRect.Left;
            float y = srcRect.Bottom + 4;
            if (y + bh > imageOrigin.Y + imgH && srcRect.Top - 4 - bh >= 8)
            {
                y = srcRect.Top - 4 - bh;
            }
            else if (y + bh > imageOrigin.Y + imgH)
            {
                y = Math.Max(8, srcRect.Top - 4 - bh);
            }
            if (!fullScreen)
            {
                if (y < 8) needTop = Math.Max(needTop, 8 - y);
                if (x < 8) needLeft = Math.Max(needLeft, 8 - x);
                if (x + bw > panelW - 8) needRight = Math.Max(needRight, (x + bw) - (panelW - 8));
            }
            desiredRects.Add((new RectangleF(x, y, bw, bh), b.Text, b.SourceText));
        }

        if (!fullScreen && translationBaseLayout.HasValue && (needTop > 0 || needLeft > 0 || needRight > 0))
        {
            var baseLayout = translationBaseLayout.Value;
            var work = ScreenOf(new Point(baseLayout.X + baseLayout.W / 2, baseLayout.Y + baseLayout.H / 2)).work;
            float expandLeft = Math.Min(needLeft, Math.Max(0, baseLayout.X - (work.X + 8)));
            float expandRight = Math.Min(needRight, Math.Max(0, (work.Right - 8) - (baseLayout.X + baseLayout.W)));
            float expandTop = Math.Min(needTop, Math.Max(0, baseLayout.Y - (work.Y + 8)));

            windowX = (int)(baseLayout.X - expandLeft);
            windowY = (int)(baseLayout.Y - expandTop);
            panelW = (int)(baseLayout.W + expandLeft + expandRight);
            panelH = (int)(baseLayout.H + expandTop);
            canvasRect = new RectangleF(baseLayout.Canvas.X + expandLeft, baseLayout.Canvas.Y + expandTop, baseLayout.Canvas.Width, baseLayout.Canvas.Height);
            imageOrigin = new PointF(baseLayout.Origin.X + expandLeft, baseLayout.Origin.Y + expandTop);
            barX = baseLayout.BarX + expandLeft;
            barY = baseLayout.BarY + expandTop;
            PInvoke.SetWindowPos(Handle, HWND.Null, windowX, windowY, panelW, panelH, SET_WINDOW_POS_FLAGS.SWP_NOZORDER);

            placedBubbles.Clear();
            foreach (var (r, txt, srcTxt) in desiredRects)
            {
                var shifted = new RectangleF(
                    Math.Clamp(r.X + expandLeft, 6, Math.Max(6, panelW - r.Width - 6)),
                    Math.Clamp(r.Y + expandTop, 6, Math.Max(6, barY - r.Height - 4)),
                    r.Width,
                    r.Height);
                placedBubbles.Add(new PlacedBubble(shifted, txt, srcTxt));
            }
            return;
        }

        foreach (var (r, txt, srcTxt) in desiredRects)
        {
            var clamped = new RectangleF(
                Math.Clamp(r.X, 6, Math.Max(6, panelW - r.Width - 6)),
                Math.Clamp(r.Y, 6, Math.Max(6, barY - r.Height - 4)),
                r.Width,
                r.Height);
            placedBubbles.Add(new PlacedBubble(clamped, txt, srcTxt));
        }
    }

    void DrawTranslationBubbles(Graphics g)
    {
        if (placedBubbles.Count == 0 && translationBubbles.Count > 0) LayoutTranslationBubbles();
        using var font = UiFont(12.5f);
        using var textBrush = new SolidBrush(Color.FromArgb(30, 30, 32));
        using var bgBrush = new SolidBrush(Color.FromArgb(245, 255, 255, 255));
        using var borderPen = new Pen(Color.FromArgb(165, 0, 122, 255), 1f);
        foreach (var p in placedBubbles)
        {
            using var path = RoundRect(p.Rect, 6);
            g.FillPath(bgBrush, path);
            g.DrawPath(borderPen, path);
            var textRect = new RectangleF(p.Rect.X + 7, p.Rect.Y + 5, Math.Max(10, p.Rect.Width - 14), Math.Max(10, p.Rect.Height - 10));
            g.DrawString(p.Text, font, textBrush, textRect);
        }
    }
}
