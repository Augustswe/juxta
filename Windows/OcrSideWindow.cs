using System.Drawing;
using System.Drawing.Drawing2D;
using System.Runtime.InteropServices;
using System.Text;
using Windows.Win32;
using Windows.Win32.Foundation;
using Windows.Win32.Graphics.Gdi;
using Windows.Win32.UI.WindowsAndMessaging;

namespace Tietu;

/// <summary>Windows 截图编辑页 OCR 侧边窗：按图片格式展示段落与分栏，支持全部复制、单击段落复制、鼠标划选部分段落复制及双向高亮。</summary>
sealed class OcrSidePanelWindow
{
    const uint WmDestroy = 0x0002;
    const uint WmSize = 0x0005;
    const uint WmPaint = 0x000F;
    const uint WmClose = 0x0010;
    const uint WmGetMinMaxInfo = 0x0024;
    const uint WmSetFont = 0x0030;
    const uint WmKeyDown = 0x0100;
    const uint WmCommand = 0x0111;
    const uint WmTimer = 0x0113;
    const uint WmCtlColorEdit = 0x0133;
    const uint WmCtlColorStatic = 0x0138;
    const uint WmMouseMove = 0x0200;
    const uint WmLButtonDown = 0x0201;
    const uint WmLButtonUp = 0x0202;

    const uint EmGetSel = 0x00B0;
    const uint EmSetSel = 0x00B1;
    const uint EmScrollCaret = 0x00B7;
    const uint EmSetTabStops = 0x00CB;
    const uint EmCharFromPos = 0x00D7;
    const uint EnChange = 0x0300;

    const int VkReturn = 0x0D;
    const int VkEscape = 0x1B;
    const int VkControl = 0x11;

    const int IdCopySelected = 10;
    const int IdCopyAll = 11;
    const int IdClose = 12;

    const int MinW = 280;
    const int MinH = 260;

    static readonly Dictionary<HWND, OcrSidePanelWindow> EditOwners = [];
    static readonly Dictionary<HWND, WNDPROC> EditOriginals = [];
    static readonly WNDPROC EditProcDelegate = EditWndProc;

    public HWND Handle { get; }
    public static OcrSidePanelWindow? Current;

    readonly OcrFormattedDocument document;
    readonly Action onClose;
    readonly Action<HashSet<int>, HashSet<int>> onHighlight;

    readonly HWND titleLabel, metaLabel, closeBtn, textEdit, statusLabel, copySelectedBtn, copyAllBtn;
    IDisposable? fontUi, fontBold, fontText;
    nint fontUiHandle, fontBoldHandle, fontTextHandle;
    HBRUSH bgBrush, cardBrush;

    Rectangle cardRect;
    HashSet<int> selectedLineIndices = [];
    HashSet<int> hoveredLineIndices = [];
    int hoveredParaIndex = -1;
    bool closed;

    bool pointerDown;
    Point pointerDownPoint;
    int pointerDownPara = -1;

    [StructLayout(LayoutKind.Sequential)]
    struct MinMaxInfo
    {
        public Point ptReserved;
        public Point ptMaxSize;
        public Point ptMaxPosition;
        public Point ptMinTrackSize;
        public Point ptMaxTrackSize;
    }

    public OcrSidePanelWindow(
        OcrFormattedDocument document,
        int lineCount,
        Rectangle anchorRect,
        Action onClose,
        Action<HashSet<int>, HashSet<int>> onHighlight)
    {
        this.document = document;
        this.onClose = onClose;
        this.onHighlight = onHighlight;

        Handle = Program.CreateRawWindow(
            WINDOW_EX_STYLE.WS_EX_TOPMOST | WINDOW_EX_STYLE.WS_EX_TOOLWINDOW,
            "TietuWindow",
            "识别文字",
            WINDOW_STYLE.WS_POPUP | WINDOW_STYLE.WS_THICKFRAME,
            anchorRect.X, anchorRect.Y, anchorRect.Width, anchorRect.Height,
            HWND.Null);
        Current = this;
        WinWindowStyling.ApplyModernFrame(Handle);

        bgBrush = PInvoke.CreateSolidBrush(new COLORREF(0x00F2F2F4));
        cardBrush = PInvoke.CreateSolidBrush(new COLORREF(0x00FFFFFF));

        try
        {
            var fu = PInvoke.CreateFont(-12, 0, 0, 0, 400, 0, 0, 0, 1, 0, 0, 0, 0, "Microsoft YaHei UI");
            var fb = PInvoke.CreateFont(-14, 0, 0, 0, 600, 0, 0, 0, 1, 0, 0, 0, 0, "Microsoft YaHei UI");
            var ft = PInvoke.CreateFont(-14, 0, 0, 0, 400, 0, 0, 0, 1, 0, 0, 0, 0, "Microsoft YaHei UI");
            fontUi = fu;
            fontBold = fb;
            fontText = ft;
            fontUiHandle = fu.DangerousGetHandle();
            fontBoldHandle = fb.DangerousGetHandle();
            fontTextHandle = ft.DangerousGetHandle();
        }
        catch
        {
        }

        titleLabel = Program.CreateRawWindow(
            0, "STATIC", "识别文字",
            WINDOW_STYLE.WS_CHILD | WINDOW_STYLE.WS_VISIBLE,
            0, 0, 80, 20, Handle);
        if (fontBoldHandle != 0) PInvoke.SendMessage(titleLabel, WmSetFont, new WPARAM((nuint)fontBoldHandle), 1);

        metaLabel = Program.CreateRawWindow(
            0, "STATIC", $"{document.Paragraphs.Count} 段 · {lineCount} 行",
            WINDOW_STYLE.WS_CHILD | WINDOW_STYLE.WS_VISIBLE,
            0, 0, 100, 18, Handle);
        ApplyUiFont(metaLabel);

        closeBtn = MakeBtn("关闭", IdClose);

        textEdit = Program.CreateRawWindow(
            0, "EDIT", document.Text,
            WINDOW_STYLE.WS_CHILD | WINDOW_STYLE.WS_VISIBLE | WINDOW_STYLE.WS_VSCROLL | WINDOW_STYLE.WS_TABSTOP
                | (WINDOW_STYLE)(0x0004u | 0x0040u | 0x0800u | 0x0100u), // ES_MULTILINE | ES_AUTOVSCROLL | ES_READONLY | ES_NOHIDESEL
            0, 0, 200, 200, Handle);
        if (fontTextHandle != 0) PInvoke.SendMessage(textEdit, WmSetFont, new WPARAM((nuint)fontTextHandle), 1);
        SetEditTabStops();
        SubclassEdit(textEdit);

        statusLabel = Program.CreateRawWindow(
            0, "STATIC", "点段或划选复制 · Ctrl+C",
            WINDOW_STYLE.WS_CHILD | WINDOW_STYLE.WS_VISIBLE,
            0, 0, 150, 18, Handle);
        ApplyUiFont(statusLabel);

        copySelectedBtn = MakeBtn("复制选中", IdCopySelected);
        copyAllBtn = MakeBtn("全部复制", IdCopyAll);
        PInvoke.EnableWindow(copySelectedBtn, false);

        LayoutControls();
        PInvoke.ShowWindow(Handle, SHOW_WINDOW_CMD.SW_SHOW);
        PInvoke.SetForegroundWindow(Handle);
        PInvoke.SetFocus(textEdit);
    }

    HWND MakeBtn(string title, int id)
    {
        var btn = Program.CreateControl(
            Handle, "BUTTON", title,
            WINDOW_STYLE.WS_CHILD | WINDOW_STYLE.WS_VISIBLE | WINDOW_STYLE.WS_TABSTOP,
            0, 0, 68, 26, (uint)id);
        ApplyUiFont(btn);
        return btn;
    }

    void ApplyUiFont(HWND hwnd)
    {
        if (fontUiHandle != 0) PInvoke.SendMessage(hwnd, WmSetFont, new WPARAM((nuint)fontUiHandle), 1);
    }

    unsafe void SetEditTabStops()
    {
        int tabStop = 32; // ~72px in dialog template units
        PInvoke.SendMessage(textEdit, EmSetTabStops, 1, (nint)(&tabStop));
    }

    void LayoutControls()
    {
        PInvoke.GetClientRect(Handle, out var cr);
        int w = Math.Max(MinW - 12, cr.right - cr.left);
        int h = Math.Max(MinH - 12, cr.bottom - cr.top);
        int pad = 12;

        Move(titleLabel, pad, 10, 64, 20);
        Move(metaLabel, pad + 68, 12, Math.Max(40, w - pad * 2 - 124), 18);
        Move(closeBtn, w - pad - 48, 8, 48, 24);

        int cardTop = 40;
        int bottomH = 42;
        int cardH = Math.Max(80, h - cardTop - bottomH);
        cardRect = new Rectangle(pad, cardTop, Math.Max(80, w - pad * 2), cardH);
        Move(textEdit, cardRect.X + 8, cardRect.Y + 6, Math.Max(40, cardRect.Width - 16), Math.Max(40, cardRect.Height - 12));

        int by = h - 32;
        Move(copyAllBtn, w - pad - 74, by - 2, 74, 26);
        Move(copySelectedBtn, w - pad - 154, by - 2, 74, 26);
        Move(statusLabel, pad, by + 3, Math.Max(40, w - pad * 2 - 162), 18);

        PInvoke.InvalidateRect(Handle, (RECT?)null, true);
    }

    static void Move(HWND hwnd, int x, int y, int w, int h)
    {
        if (!hwnd.IsNull) PInvoke.MoveWindow(hwnd, x, y, Math.Max(1, w), Math.Max(1, h), true);
    }

    public void MoveOffset(int dx, int dy)
    {
        if (Handle.IsNull || !PInvoke.IsWindow(Handle)) return;
        PInvoke.GetWindowRect(Handle, out var r);
        PInvoke.SetWindowPos(Handle, HWND.Null, r.left + dx, r.top + dy, 0, 0,
            SET_WINDOW_POS_FLAGS.SWP_NOSIZE | SET_WINDOW_POS_FLAGS.SWP_NOZORDER | SET_WINDOW_POS_FLAGS.SWP_NOACTIVATE);
    }

    public void HighlightFromEditor(int? lineIndex)
    {
        hoveredLineIndices.Clear();
        hoveredParaIndex = -1;
        if (lineIndex.HasValue)
        {
            int pIdx = document.Paragraphs.FindIndex(p => p.LineIndices.Contains(lineIndex.Value));
            if (pIdx >= 0) hoveredParaIndex = pIdx;
            hoveredLineIndices.Add(lineIndex.Value);
        }
        onHighlight(selectedLineIndices, hoveredLineIndices);
    }

    public void FocusFromEditor(int lineIndex)
    {
        int pIdx = document.Paragraphs.FindIndex(p => p.LineIndices.Contains(lineIndex));
        if (pIdx < 0) return;
        var para = document.Paragraphs[pIdx];
        PInvoke.SetForegroundWindow(Handle);
        PInvoke.SetFocus(textEdit);
        PInvoke.SendMessage(textEdit, EmSetSel, (nuint)para.Start, para.Start + para.Length);
        PInvoke.SendMessage(textEdit, EmScrollCaret, 0, 0);
        SyncSelectionFromEdit();
    }

    public bool CopySelectionIfNonEmpty()
    {
        var (start, end) = GetSelection();
        if (end <= start) return false;
        CopyRange(start, end, "已复制选中文字");
        return true;
    }

    public void CopyAll()
    {
        PInvoke.SendMessage(textEdit, EmSetSel, 0, document.Text.Length);
        SyncSelectionFromEdit();
        Program.WriteTextToClipboard(document.Text, document.Html);
        FlashStatus("已复制全部文字");
    }

    public void Close()
    {
        if (closed) return;
        closed = true;
        if (Current == this) Current = null;
        if (!Handle.IsNull && PInvoke.IsWindow(Handle))
        {
            PInvoke.DestroyWindow(Handle);
        }
    }

    void FlashStatus(string text)
    {
        PInvoke.SetWindowText(statusLabel, text);
        PInvoke.KillTimer(Handle, 1);
        PInvoke.SetTimer(Handle, 1, 1600, null);
    }

    unsafe (int Start, int End) GetSelection()
    {
        int s = 0, e = 0;
        PInvoke.SendMessage(textEdit, EmGetSel, (nuint)(&s), (nint)(&e));
        return (Math.Max(0, s), Math.Max(0, e));
    }

    void SyncSelectionFromEdit()
    {
        var (start, end) = GetSelection();
        bool hasSel = end > start;
        PInvoke.EnableWindow(copySelectedBtn, hasSel);
        selectedLineIndices.Clear();
        if (hasSel)
        {
            foreach (var span in document.LineSpans)
            {
                int overlapStart = Math.Max(start, span.Start);
                int overlapEnd = Math.Min(end, span.Start + span.Length);
                if (overlapEnd > overlapStart)
                {
                    selectedLineIndices.Add(span.LineIndex);
                }
            }
        }
        onHighlight(selectedLineIndices, hoveredLineIndices);
    }

    void CopyRange(int start, int end, string notice)
    {
        int s = Math.Clamp(start, 0, document.Text.Length);
        int e = Math.Clamp(end, s, document.Text.Length);
        if (e <= s) return;
        var selected = document.Text[s..e];
        string? html = null;
        if (selected.Contains('\t'))
        {
            var rows = selected.Replace("\r\n", "\n").Split('\n', StringSplitOptions.RemoveEmptyEntries)
                .Select(r => r.Split('\t')).ToList();
            if (rows.Any(r => r.Length > 1))
            {
                var h = new StringBuilder("<table><tbody>");
                foreach (var r in rows)
                {
                    h.Append("<tr>");
                    foreach (var c in r) h.Append("<td>").Append(System.Net.WebUtility.HtmlEncode(c)).Append("</td>");
                    h.Append("</tr>");
                }
                h.Append("</tbody></table>");
                html = h.ToString();
            }
        }
        Program.WriteTextToClipboard(selected, html);
        FlashStatus(notice);
    }

    int ParagraphAtClientPoint(Point pt)
    {
        int lp = (pt.Y << 16) | (pt.X & 0xFFFF);
        int res = unchecked((int)PInvoke.SendMessage(textEdit, EmCharFromPos, 0, lp).Value);
        int charIndex = res & 0xFFFF;
        for (int i = 0; i < document.Paragraphs.Count; i++)
        {
            var p = document.Paragraphs[i];
            if (charIndex >= p.Start && charIndex < p.Start + p.Length)
                return i;
        }
        return -1;
    }

    public unsafe LRESULT HandleMessage(uint msg, WPARAM wParam, LPARAM lParam)
    {
        switch (msg)
        {
            case WmGetMinMaxInfo:
                var mmi = (MinMaxInfo*)lParam.Value;
                mmi->ptMinTrackSize = new Point(MinW, MinH);
                return default;
            case WmSize:
                LayoutControls();
                return default;
            case WmPaint:
                PaintCard();
                return default;
            case WmTimer:
                if (wParam.Value == 1)
                {
                    PInvoke.KillTimer(Handle, 1);
                    PInvoke.SetWindowText(statusLabel, "点段或划选复制 · Ctrl+C");
                }
                return default;
            case WmCtlColorEdit:
                PInvoke.SetBkMode(new HDC((nint)wParam.Value), BACKGROUND_MODE.TRANSPARENT);
                PInvoke.SetTextColor(new HDC((nint)wParam.Value), new COLORREF(0x001E1E1E));
                return new LRESULT((nint)cardBrush.Value);
            case WmCtlColorStatic:
                PInvoke.SetBkMode(new HDC((nint)wParam.Value), BACKGROUND_MODE.TRANSPARENT);
                PInvoke.SetTextColor(new HDC((nint)wParam.Value), new COLORREF(0x00444444));
                return new LRESULT((nint)bgBrush.Value);
            case WmCommand:
                int id = (int)(wParam.Value & 0xFFFF);
                int code = (int)((wParam.Value >> 16) & 0xFFFF);
                if (id == IdCopySelected) CopySelectionIfNonEmpty();
                else if (id == IdCopyAll) CopyAll();
                else if (id == IdClose) { Close(); onClose(); }
                else if ((HWND)lParam.Value == textEdit && code == EnChange) SyncSelectionFromEdit();
                return default;
            case WmKeyDown:
                int key = (int)wParam.Value;
                if (key == VkEscape) { Close(); onClose(); return default; }
                bool ctrl = (PInvoke.GetKeyState(VkControl) & 0x8000) != 0;
                if (ctrl && key == 'T') { Close(); onClose(); return default; }
                if (ctrl && key == 'C')
                {
                    if (!CopySelectionIfNonEmpty()) CopyAll();
                    return default;
                }
                return default;
            case WmClose:
                Close();
                onClose();
                return default;
            case WmDestroy:
                PInvoke.KillTimer(Handle, 1);
                EditOwners.Remove(textEdit);
                EditOriginals.Remove(textEdit);
                fontUi?.Dispose();
                fontBold?.Dispose();
                fontText?.Dispose();
                if (!bgBrush.IsNull) PInvoke.DeleteObject(bgBrush);
                if (!cardBrush.IsNull) PInvoke.DeleteObject(cardBrush);
                if (Current == this) Current = null;
                return default;
        }
        return PInvoke.DefWindowProc(Handle, msg, wParam, lParam);
    }

    unsafe void PaintCard()
    {
        var hdc = PInvoke.BeginPaint(Handle, out var ps);
        try
        {
            using var g = Graphics.FromHdc((IntPtr)hdc.Value);
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.Clear(Color.FromArgb(242, 242, 244));
            if (cardRect.Width >= 10 && cardRect.Height >= 10)
            {
                using var path = new GraphicsPath();
                int d = 18;
                path.AddArc(cardRect.X, cardRect.Y, d, d, 180, 90);
                path.AddArc(cardRect.Right - d, cardRect.Y, d, d, 270, 90);
                path.AddArc(cardRect.Right - d, cardRect.Bottom - d, d, d, 0, 90);
                path.AddArc(cardRect.X, cardRect.Bottom - d, d, d, 90, 90);
                path.CloseFigure();
                using var fill = new SolidBrush(Color.White);
                using var border = new Pen(Color.FromArgb(216, 218, 222), 1f);
                g.FillPath(fill, path);
                g.DrawPath(border, path);
            }
        }
        finally
        {
            PInvoke.EndPaint(Handle, in ps);
        }
    }

    void SubclassEdit(HWND edit)
    {
        EditOwners[edit] = this;
        var ptr = Marshal.GetFunctionPointerForDelegate(EditProcDelegate);
        var prev = PInvoke.SetWindowLongPtr(edit, WINDOW_LONG_PTR_INDEX.GWLP_WNDPROC, ptr);
        EditOriginals[edit] = Marshal.GetDelegateForFunctionPointer<WNDPROC>(prev);
    }

    static LRESULT EditWndProc(HWND hwnd, uint msg, WPARAM wParam, LPARAM lParam)
    {
        if (EditOwners.TryGetValue(hwnd, out var owner))
        {
            if (msg == WmKeyDown)
            {
                int key = (int)wParam.Value;
                bool ctrl = (PInvoke.GetKeyState(VkControl) & 0x8000) != 0;
                if (key == VkEscape || (ctrl && key == 'T'))
                {
                    owner.Close();
                    owner.onClose();
                    return default;
                }
                if (ctrl && key == 'A')
                {
                    PInvoke.SendMessage(hwnd, EmSetSel, 0, -1);
                    owner.SyncSelectionFromEdit();
                    return default;
                }
                if (ctrl && key == 'C')
                {
                    if (!owner.CopySelectionIfNonEmpty()) owner.CopyAll();
                    return default;
                }
            }
            if (msg == WmLButtonDown)
            {
                int x = (short)(lParam.Value & 0xFFFF);
                int y = (short)((lParam.Value >> 16) & 0xFFFF);
                owner.pointerDown = true;
                owner.pointerDownPoint = new Point(x, y);
                owner.pointerDownPara = owner.ParagraphAtClientPoint(owner.pointerDownPoint);
            }
            if (msg == WmMouseMove)
            {
                int x = (short)(lParam.Value & 0xFFFF);
                int y = (short)((lParam.Value >> 16) & 0xFFFF);
                if (owner.pointerDown)
                {
                    var res = PInvoke.CallWindowProc(EditOriginals[hwnd], hwnd, msg, wParam, lParam);
                    owner.SyncSelectionFromEdit();
                    return res;
                }
                int pIdx = owner.ParagraphAtClientPoint(new Point(x, y));
                if (pIdx != owner.hoveredParaIndex)
                {
                    owner.hoveredParaIndex = pIdx;
                    owner.hoveredLineIndices.Clear();
                    if (pIdx >= 0 && pIdx < owner.document.Paragraphs.Count)
                    {
                        foreach (var li in owner.document.Paragraphs[pIdx].LineIndices)
                            owner.hoveredLineIndices.Add(li);
                    }
                    owner.onHighlight(owner.selectedLineIndices, owner.hoveredLineIndices);
                }
            }
            if (msg == WmLButtonUp)
            {
                int x = (short)(lParam.Value & 0xFFFF);
                int y = (short)((lParam.Value >> 16) & 0xFFFF);
                var res = PInvoke.CallWindowProc(EditOriginals[hwnd], hwnd, msg, wParam, lParam);
                bool wasDown = owner.pointerDown;
                owner.pointerDown = false;
                if (wasDown)
                {
                    double dx = x - owner.pointerDownPoint.X;
                    double dy = y - owner.pointerDownPoint.Y;
                    double dist = Math.Sqrt(dx * dx + dy * dy);
                    var (s, e) = owner.GetSelection();
                    if (dist >= 4 && e > s)
                    {
                        owner.SyncSelectionFromEdit();
                        owner.CopyRange(s, e, "已复制选中文字");
                    }
                    else if (dist < 4 && owner.pointerDownPara >= 0 && owner.pointerDownPara < owner.document.Paragraphs.Count)
                    {
                        var para = owner.document.Paragraphs[owner.pointerDownPara];
                        PInvoke.SendMessage(hwnd, EmSetSel, (nuint)para.Start, para.Start + para.Length);
                        owner.SyncSelectionFromEdit();
                        owner.CopyRange(para.Start, para.Start + para.Length, $"已复制第 {owner.pointerDownPara + 1} 段");
                    }
                    else
                    {
                        owner.SyncSelectionFromEdit();
                    }
                }
                return res;
            }
        }
        return EditOriginals.TryGetValue(hwnd, out var orig)
            ? PInvoke.CallWindowProc(orig, hwnd, msg, wParam, lParam)
            : PInvoke.DefWindowProc(hwnd, msg, wParam, lParam);
    }
}
