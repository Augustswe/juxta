using System.Drawing;
using System.Drawing.Drawing2D;
using System.Runtime.InteropServices;
using System.Text;
using Windows.Win32;
using Windows.Win32.Foundation;
using Windows.Win32.Graphics.Gdi;
using Windows.Win32.UI.Controls.Dialogs;
using Windows.Win32.UI.WindowsAndMessaging;

namespace Tietu;

/// <summary>Windows 独立翻译面板：小巧紧凑、尺寸位置记忆、译文/对照/原文、粘贴即译、截图粘贴 OCR、流式分段与格式保留。</summary>
sealed class TranslationPanelWindow
{
    const uint WmDestroy = 0x0002;
    const uint WmMove = 0x0003;
    const uint WmSize = 0x0005;
    const uint WmSetFocus = 0x0007;
    const uint WmPaint = 0x000F;
    const uint WmClose = 0x0010;
    const uint WmGetMinMaxInfo = 0x0024;
    const uint WmSetFont = 0x0030;
    const uint WmKeyDown = 0x0100;
    const uint WmKeyUp = 0x0101;
    const uint WmChar = 0x0102;
    const uint WmCommand = 0x0111;
    const uint WmCtlColorEdit = 0x0133;
    const uint WmCtlColorStatic = 0x0138;
    const uint WmContextMenu = 0x007B;
    const uint WmLButtonUp = 0x0202;
    const uint WmPaste = 0x0302;

    const uint EmGetSel = 0x00B0;

    const uint CbAddString = 0x0143;
    const uint CbResetContent = 0x014B;
    const uint CbSetCurSel = 0x014E;
    const uint CbGetCurSel = 0x0147;
    const uint BmGetCheck = 0x00F0;
    const uint BmSetCheck = 0x00F1;

    const int VkReturn = 0x0D;
    const int VkShift = 0x10;
    const int VkControl = 0x11;
    const int VkV = 0x56;
    const int CfUnicodeText = 13;

    const int DefaultW = 480;
    const int DefaultH = 380;
    const int MinW = 400;
    const int MinH = 310;
    const int ExpandedW = 680;
    const int ExpandedH = 530;

    const int IdModeTranslation = 10;
    const int IdModeBilingual = 11;
    const int IdModeSource = 12;
    const int IdCollapse = 13;
    const int IdPin = 14;
    const int IdExpand = 15;
    const int IdLang = 16;
    const int IdAutoPaste = 17;
    const int IdModelCombo = 18;
    const int IdFormat = 19;
    const int IdOpen = 21;
    const int IdClear = 22;
    const int IdCopy = 24;
    const int IdSpeakInput = 25;
    const int IdSpeakOutput = 26;
    const int IdPhonetic = 27;
    const int IdPhoneticLabel = 28;
    const int IdPhoneticUs = 29;
    const int IdPhoneticUk = 30;
    const int IdSrcPhoneticLabel = 31;
    const int IdSrcPhoneticUs = 32;
    const int IdSrcPhoneticUk = 33;
    const int IdSelectionSpeak = 34;

    enum ViewMode { Translation, Bilingual, Source }

    static readonly Dictionary<HWND, TranslationPanelWindow> EditOwners = [];
    static readonly Dictionary<HWND, WNDPROC> EditOriginals = [];
    static readonly WNDPROC InputEditProcDelegate = InputEditWndProc;
    static readonly WNDPROC OutputEditProcDelegate = OutputEditWndProc;

    public HWND Handle { get; }
    public static TranslationPanelWindow? Current;

    readonly HWND modeTransBtn, modeBiBtn, modeSrcBtn;
    readonly HWND collapseBtn, pinBtn, expandBtn;
    readonly HWND langBtn, autoPasteCheck, modelCombo;
    readonly HWND inputEdit, outputEdit;
    readonly HWND formatBtn, readInputBtn, submitHintLabel;
    readonly HWND srcPhoneticLabel, srcPhoneticUsBtn, srcPhoneticUkBtn;
    readonly HWND phoneticLabel, phoneticUsBtn, phoneticUkBtn, selectionSpeakBtn;
    readonly HWND statusLabel, phoneticBtn, speakOutputBtn, openBtn, clearBtn, copyBtn;

    IDisposable? fontUi, fontText;
    nint fontUiHandle, fontTextHandle;
    HBRUSH bgBrush, cardBrush;

    ViewMode viewMode = ViewMode.Translation;
    bool inputCollapsed;
    bool pinned = true;
    bool running;
    TranslationFormat currentFormat = TranslationFormat.Auto;

    [StructLayout(LayoutKind.Sequential)]
    struct MinMaxInfo
    {
        public Point ptReserved;
        public Point ptMaxSize;
        public Point ptMaxPosition;
        public Point ptMinTrackSize;
        public Point ptMaxTrackSize;
    }
    TranslationFormat lastOutputFormat = TranslationFormat.Plain;
    string lastInputText = "";
    string lastTranslatedText = "";
    TranslationLanguage lastResolvedTarget = TranslationLanguage.SavedTarget;
    List<string> cachedModels = [];
    string modelsLoadedBase = "";
    CancellationTokenSource? translateCts;
    CancellationTokenSource? ocrCts;
    CancellationTokenSource? modelCts;
    CancellationTokenSource? phoneticCts;
    CancellationTokenSource? selLookupCts;
    PhoneticInfo? currentSourcePhonetic;
    PhoneticInfo? currentTargetPhonetic;
    bool autoShowPhonetics = true;
    bool phoneticLoading;
    string selectedOutputSnippet = "";
    int phoneticGen;
    int selLookupGen;
    int generation;

    Rectangle inputCardRect, outputCardRect;

    TranslationPanelWindow()
    {
        pinned = Program.Settings.TranslationPanelPinned;
        currentFormat = TranslationFormatHelper.ParseSaved(Program.Settings.TranslationPanelFormat);

        var rect = InitialFrame();
        Handle = Program.CreateRawWindow(
            (pinned ? WINDOW_EX_STYLE.WS_EX_TOPMOST : 0) | WINDOW_EX_STYLE.WS_EX_TOOLWINDOW,
            "TietuWindow",
            "翻译",
            WINDOW_STYLE.WS_OVERLAPPEDWINDOW,
            rect.X, rect.Y, rect.Width, rect.Height,
            HWND.Null);
        Current = this;
        WinWindowStyling.ApplyModernFrame(Handle);

        bgBrush = PInvoke.CreateSolidBrush(new COLORREF(0x00EFEFF1));
        cardBrush = PInvoke.CreateSolidBrush(new COLORREF(0x00FFFFFF));

        try
        {
            var fu = PInvoke.CreateFont(-13, 0, 0, 0, 500, 0, 0, 0, 1, 0, 0, 0, 0, "Microsoft YaHei UI");
            var ft = PInvoke.CreateFont(-15, 0, 0, 0, 400, 0, 0, 0, 1, 0, 0, 0, 0, "Microsoft YaHei UI");
            fontUi = fu;
            fontText = ft;
            fontUiHandle = fu.DangerousGetHandle();
            fontTextHandle = ft.DangerousGetHandle();
        }
        catch
        {
        }

        modeTransBtn = MakeBtn("译文", IdModeTranslation);
        modeBiBtn = MakeBtn("对照", IdModeBilingual);
        modeSrcBtn = MakeBtn("原文", IdModeSource);
        collapseBtn = MakeBtn("收起", IdCollapse);
        pinBtn = MakeBtn(pinned ? "已置顶" : "置顶", IdPin);
        expandBtn = MakeBtn("大小", IdExpand);

        langBtn = MakeBtn("", IdLang);
        autoPasteCheck = Program.CreateControl(
            Handle, "BUTTON", "粘贴即译",
            WINDOW_STYLE.WS_CHILD | WINDOW_STYLE.WS_VISIBLE | WINDOW_STYLE.WS_TABSTOP | (WINDOW_STYLE)0x0003u,
            0, 0, 80, 22, IdAutoPaste);
        ApplyUiFont(autoPasteCheck);
        PInvoke.SendMessage(autoPasteCheck, BmSetCheck, (nuint)(Program.Settings.TranslationAutoTranslateOnPaste ? 1 : 0), 0);

        modelCombo = Program.CreateControl(
            Handle, "COMBOBOX", "",
            WINDOW_STYLE.WS_CHILD | WINDOW_STYLE.WS_VISIBLE | WINDOW_STYLE.WS_TABSTOP | WINDOW_STYLE.WS_VSCROLL | (WINDOW_STYLE)(0x0003u | 0x0040u),
            0, 0, 160, 220, IdModelCombo);
        ApplyUiFont(modelCombo);

        inputEdit = Program.CreateRawWindow(
            (WINDOW_EX_STYLE)0, "EDIT", "",
            WINDOW_STYLE.WS_CHILD | WINDOW_STYLE.WS_VISIBLE | WINDOW_STYLE.WS_VSCROLL | WINDOW_STYLE.WS_TABSTOP
                | (WINDOW_STYLE)(0x0004u | 0x0040u | 0x1000u),
            0, 0, 100, 100, Handle);
        ApplyTextFont(inputEdit);
        SubclassInputEdit(inputEdit);

        outputEdit = Program.CreateRawWindow(
            (WINDOW_EX_STYLE)0, "EDIT", "",
            WINDOW_STYLE.WS_CHILD | WINDOW_STYLE.WS_VISIBLE | WINDOW_STYLE.WS_VSCROLL | WINDOW_STYLE.WS_TABSTOP
                | (WINDOW_STYLE)(0x0004u | 0x0040u | 0x0800u), // ES_READONLY
            0, 0, 100, 100, Handle);
        ApplyTextFont(outputEdit);
        SubclassOutputEdit(outputEdit);

        srcPhoneticLabel = Program.CreateControl(
            Handle, "STATIC", "",
            WINDOW_STYLE.WS_CHILD | (WINDOW_STYLE)0x0100u,
            0, 0, 100, 18, IdSrcPhoneticLabel);
        ApplyUiFont(srcPhoneticLabel);
        srcPhoneticUsBtn = MakeBtn("美", IdSrcPhoneticUs);
        srcPhoneticUkBtn = MakeBtn("英", IdSrcPhoneticUk);
        PInvoke.ShowWindow(srcPhoneticUsBtn, SHOW_WINDOW_CMD.SW_HIDE);
        PInvoke.ShowWindow(srcPhoneticUkBtn, SHOW_WINDOW_CMD.SW_HIDE);

        formatBtn = MakeBtn(currentFormat.InlineTitle(), IdFormat);
        readInputBtn = MakeBtn("朗读", IdSpeakInput);
        submitHintLabel = Program.CreateRawWindow(
            (WINDOW_EX_STYLE)0, "STATIC", "Enter 翻译 · Shift+Enter 换行",
            WINDOW_STYLE.WS_CHILD | WINDOW_STYLE.WS_VISIBLE,
            0, 0, 175, 18, Handle);
        ApplyUiFont(submitHintLabel);

        phoneticLabel = Program.CreateControl(
            Handle, "STATIC", "",
            WINDOW_STYLE.WS_CHILD | (WINDOW_STYLE)0x0100u, // SS_NOTIFY
            0, 0, 100, 20, IdPhoneticLabel);
        ApplyUiFont(phoneticLabel);
        phoneticUsBtn = MakeBtn("美", IdPhoneticUs);
        phoneticUkBtn = MakeBtn("英", IdPhoneticUk);
        selectionSpeakBtn = MakeBtn("读选中", IdSelectionSpeak);
        PInvoke.ShowWindow(phoneticUsBtn, SHOW_WINDOW_CMD.SW_HIDE);
        PInvoke.ShowWindow(phoneticUkBtn, SHOW_WINDOW_CMD.SW_HIDE);
        PInvoke.ShowWindow(selectionSpeakBtn, SHOW_WINDOW_CMD.SW_HIDE);

        statusLabel = Program.CreateRawWindow(
            (WINDOW_EX_STYLE)0, "STATIC", "粘贴或输入文本/截图，按 Enter 翻译",
            WINDOW_STYLE.WS_CHILD | WINDOW_STYLE.WS_VISIBLE,
            0, 0, 100, 20, Handle);
        ApplyUiFont(statusLabel);

        phoneticBtn = MakeBtn("音标", IdPhonetic);
        speakOutputBtn = MakeBtn("朗读", IdSpeakOutput);
        openBtn = MakeBtn("打开", IdOpen);
        clearBtn = MakeBtn("清空", IdClear);
        copyBtn = MakeBtn("复制", IdCopy);

        SpeechService.StateChanged += OnSpeechStateChanged;
        RefreshLanguageUi();
        RefreshModelMenu();
        PrefetchModelsIfNeeded();
        LayoutControls();
        UpdateModeButtons();
        UpdateActionStates();

        PInvoke.ShowWindow(Handle, SHOW_WINDOW_CMD.SW_SHOW);
        PInvoke.SetForegroundWindow(Handle);
        PInvoke.SetFocus(inputEdit);
    }

    public static void Toggle()
    {
        if (Current == null)
        {
            new TranslationPanelWindow();
            return;
        }
        if (PInvoke.IsWindowVisible(Current.Handle))
        {
            Current.SaveFrame();
            PInvoke.ShowWindow(Current.Handle, SHOW_WINDOW_CMD.SW_HIDE);
        }
        else
        {
            Current.RefreshLanguageUi();
            Current.RefreshModelMenu();
            Current.PrefetchModelsIfNeeded();
            PInvoke.ShowWindow(Current.Handle, SHOW_WINDOW_CMD.SW_SHOW);
            PInvoke.SetForegroundWindow(Current.Handle);
            PInvoke.SetFocus(Current.inputEdit);
        }
    }

    public static void Show()
    {
        if (Current == null)
        {
            new TranslationPanelWindow();
            return;
        }
        Current.RefreshLanguageUi();
        Current.RefreshModelMenu();
        Current.PrefetchModelsIfNeeded();
        Current.UpdateSpeechUi();
        PInvoke.ShowWindow(Current.Handle, SHOW_WINDOW_CMD.SW_SHOW);
        PInvoke.SetForegroundWindow(Current.Handle);
        PInvoke.SetFocus(Current.inputEdit);
    }

    public static void ShowWithText(string text)
    {
        Show();
        if (Current == null) return;
        if (Current.inputCollapsed)
        {
            Current.inputCollapsed = false;
            Current.LayoutControls();
            Current.UpdateModeButtons();
        }
        PInvoke.SetWindowText(Current.inputEdit, text.Replace("\r\n", "\n").Replace("\n", "\r\n"));
        Current.lastInputText = text;
        Current.lastTranslatedText = "";
        PInvoke.SetWindowText(Current.outputEdit, "");
        Current.ClearPhonetic();
        Current.UpdateActionStates();
        Current.StartTranslation();
    }

    public static void SyncTargetLanguage() => Current?.RefreshLanguageUi();
    public static void RefreshModelIfOpen()
    {
        if (Current == null) return;
        Current.modelsLoadedBase = "";
        Current.RefreshModelMenu();
        Current.PrefetchModelsIfNeeded();
    }

    HWND MakeBtn(string title, int id)
    {
        var btn = Program.CreateControl(
            Handle, "BUTTON", title,
            WINDOW_STYLE.WS_CHILD | WINDOW_STYLE.WS_VISIBLE | WINDOW_STYLE.WS_TABSTOP,
            0, 0, 60, 24, (uint)id);
        ApplyUiFont(btn);
        return btn;
    }

    void ApplyUiFont(HWND hwnd)
    {
        if (fontUiHandle != 0) PInvoke.SendMessage(hwnd, WmSetFont, new WPARAM((nuint)fontUiHandle), 1);
    }

    void ApplyTextFont(HWND hwnd)
    {
        if (fontTextHandle != 0) PInvoke.SendMessage(hwnd, WmSetFont, new WPARAM((nuint)fontTextHandle), 1);
    }

    static Rectangle InitialFrame()
    {
        var saved = Program.Settings.TranslationPanelRect;
        if (saved != null && saved.Length == 4 && saved[2] >= MinW && saved[3] >= MinH)
        {
            return ClampToWorkArea(new Rectangle(saved[0], saved[1], saved[2], saved[3]));
        }
        int sw = Math.Max(800, PInvoke.GetSystemMetrics(SYSTEM_METRICS_INDEX.SM_CXSCREEN));
        int sh = Math.Max(600, PInvoke.GetSystemMetrics(SYSTEM_METRICS_INDEX.SM_CYSCREEN));
        return ClampToWorkArea(new Rectangle((sw - DefaultW) / 2, (sh - DefaultH) / 2, DefaultW, DefaultH));
    }

    static Rectangle ClampToWorkArea(Rectangle r)
    {
        var center = new Point(r.X + r.Width / 2, r.Y + r.Height / 2);
        var mon = PInvoke.MonitorFromPoint(center, MONITOR_FROM_FLAGS.MONITOR_DEFAULTTONEAREST);
        var info = new MONITORINFO { cbSize = (uint)Marshal.SizeOf<MONITORINFO>() };
        var work = PInvoke.GetMonitorInfo(mon, ref info)
            ? Rectangle.FromLTRB(info.rcWork.left, info.rcWork.top, info.rcWork.right, info.rcWork.bottom)
            : new Rectangle(0, 0, 1920, 1080);
        int w = Math.Clamp(r.Width, MinW, Math.Max(MinW, work.Width - 24));
        int h = Math.Clamp(r.Height, MinH, Math.Max(MinH, work.Height - 24));
        int x = Math.Clamp(r.X, work.Left + 8, work.Right - w - 8);
        int y = Math.Clamp(r.Y, work.Top + 8, work.Bottom - h - 8);
        return new Rectangle(x, y, w, h);
    }

    public void SaveFrame()
    {
        if (Handle.IsNull || !PInvoke.IsWindow(Handle)) return;
        PInvoke.GetWindowRect(Handle, out var r);
        int w = r.right - r.left;
        int h = r.bottom - r.top;
        if (w < MinW || h < MinH) return;
        Program.Settings.TranslationPanelRect = [r.left, r.top, w, h];
        Program.SaveSettings();
    }

    void LayoutControls()
    {
        PInvoke.GetClientRect(Handle, out var cr);
        int w = Math.Max(MinW - 16, cr.right - cr.left);
        int h = Math.Max(MinH - 36, cr.bottom - cr.top);
        int pad = 12;

        // Row 1: mode + window tools
        Move(modeTransBtn, pad, 8, 48, 24);
        Move(modeBiBtn, pad + 50, 8, 48, 24);
        Move(modeSrcBtn, pad + 100, 8, 48, 24);
        Move(expandBtn, w - pad - 44, 8, 44, 24);
        Move(pinBtn, w - pad - 96, 8, 48, 24);
        Move(collapseBtn, w - pad - 144, 8, 44, 24);

        // Row 2: language pill + auto paste + model
        Move(langBtn, pad, 40, 104, 24);
        Move(autoPasteCheck, pad + 112, 41, 78, 22);
        int modelW = Math.Clamp(w - (pad + 198 + pad), 100, 185);
        Move(modelCombo, w - pad - modelW, 40, modelW, 24);

        // Cards area
        int topY = 72;
        int bottomBarH = 34;
        int availH = Math.Max(120, h - topY - bottomBarH - 8);
        int innerW = w - pad * 2;

        bool showInput = viewMode == ViewMode.Source || (viewMode != ViewMode.Source && !inputCollapsed);
        bool showOutput = viewMode != ViewMode.Source;

        PInvoke.ShowWindow(inputEdit, showInput ? SHOW_WINDOW_CMD.SW_SHOW : SHOW_WINDOW_CMD.SW_HIDE);
        PInvoke.ShowWindow(readInputBtn, showInput ? SHOW_WINDOW_CMD.SW_SHOW : SHOW_WINDOW_CMD.SW_HIDE);
        PInvoke.ShowWindow(formatBtn, showInput ? SHOW_WINDOW_CMD.SW_SHOW : SHOW_WINDOW_CMD.SW_HIDE);
        PInvoke.ShowWindow(submitHintLabel, showInput ? SHOW_WINDOW_CMD.SW_SHOW : SHOW_WINDOW_CMD.SW_HIDE);

        bool showSrcPhonetic = showInput && autoShowPhonetics && currentSourcePhonetic != null && !string.IsNullOrWhiteSpace(currentSourcePhonetic.DisplaySummary);
        bool showSrcEnAudio = showSrcPhonetic && currentSourcePhonetic != null &&
            (PhoneticService.DetectKind(currentSourcePhonetic.Text, TranslationLanguage.SavedSource) == "en" || currentSourcePhonetic.UsPhonetic != null || currentSourcePhonetic.UkPhonetic != null);
        PInvoke.ShowWindow(srcPhoneticLabel, showSrcPhonetic ? SHOW_WINDOW_CMD.SW_SHOW : SHOW_WINDOW_CMD.SW_HIDE);
        PInvoke.ShowWindow(srcPhoneticUsBtn, showSrcEnAudio ? SHOW_WINDOW_CMD.SW_SHOW : SHOW_WINDOW_CMD.SW_HIDE);
        PInvoke.ShowWindow(srcPhoneticUkBtn, showSrcEnAudio ? SHOW_WINDOW_CMD.SW_SHOW : SHOW_WINDOW_CMD.SW_HIDE);

        PInvoke.ShowWindow(outputEdit, showOutput ? SHOW_WINDOW_CMD.SW_SHOW : SHOW_WINDOW_CMD.SW_HIDE);
        bool showPhonetic = showOutput && autoShowPhonetics && currentTargetPhonetic != null && !string.IsNullOrWhiteSpace(currentTargetPhonetic.DisplaySummary);
        bool showEnAudio = showPhonetic && currentTargetPhonetic != null &&
            (PhoneticService.DetectKind(currentTargetPhonetic.Text, lastResolvedTarget) == "en" || currentTargetPhonetic.UsPhonetic != null || currentTargetPhonetic.UkPhonetic != null);
        bool showSelSpeak = showOutput && !string.IsNullOrEmpty(selectedOutputSnippet);
        PInvoke.ShowWindow(phoneticLabel, showPhonetic ? SHOW_WINDOW_CMD.SW_SHOW : SHOW_WINDOW_CMD.SW_HIDE);
        PInvoke.ShowWindow(phoneticUsBtn, showEnAudio ? SHOW_WINDOW_CMD.SW_SHOW : SHOW_WINDOW_CMD.SW_HIDE);
        PInvoke.ShowWindow(phoneticUkBtn, showEnAudio ? SHOW_WINDOW_CMD.SW_SHOW : SHOW_WINDOW_CMD.SW_HIDE);
        PInvoke.ShowWindow(selectionSpeakBtn, showSelSpeak ? SHOW_WINDOW_CMD.SW_SHOW : SHOW_WINDOW_CMD.SW_HIDE);

        if (showInput && showOutput)
        {
            int gap = 8;
            int eachH = (availH - gap) / 2;
            inputCardRect = new Rectangle(pad, topY, innerW, eachH);
            outputCardRect = new Rectangle(pad, topY + eachH + gap, innerW, availH - eachH - gap);
        }
        else if (showInput)
        {
            inputCardRect = new Rectangle(pad, topY, innerW, availH);
            outputCardRect = Rectangle.Empty;
        }
        else
        {
            inputCardRect = Rectangle.Empty;
            outputCardRect = new Rectangle(pad, topY, innerW, availH);
        }

        if (showInput)
        {
            int srcPhReserve = showSrcPhonetic ? 22 : 0;
            Move(inputEdit, inputCardRect.X + 8, inputCardRect.Y + 6, Math.Max(40, inputCardRect.Width - 16), Math.Max(30, inputCardRect.Height - 36 - srcPhReserve));
            if (showSrcPhonetic)
            {
                int srcAudioW = showSrcEnAudio ? 60 : 0;
                Move(srcPhoneticLabel, inputCardRect.X + 10, inputCardRect.Bottom - 50, Math.Max(40, inputCardRect.Width - 20 - srcAudioW), 18);
                if (showSrcEnAudio)
                {
                    Move(srcPhoneticUsBtn, inputCardRect.Right - 64, inputCardRect.Bottom - 51, 26, 20);
                    Move(srcPhoneticUkBtn, inputCardRect.Right - 34, inputCardRect.Bottom - 51, 26, 20);
                }
            }
            Move(readInputBtn, inputCardRect.X + 8, inputCardRect.Bottom - 28, 46, 22);
            Move(submitHintLabel, inputCardRect.Right - 252, inputCardRect.Bottom - 25, 160, 18);
            Move(formatBtn, inputCardRect.Right - 86, inputCardRect.Bottom - 28, 78, 22);
        }
        if (showOutput)
        {
            int phReserve = (showPhonetic || showSelSpeak) ? 26 : 0;
            Move(outputEdit, outputCardRect.X + 8, outputCardRect.Y + 6, Math.Max(40, outputCardRect.Width - 16), Math.Max(30, outputCardRect.Height - 12 - phReserve));
            if (showPhonetic || showSelSpeak)
            {
                int rightUsed = 8;
                if (showEnAudio)
                {
                    Move(phoneticUkBtn, outputCardRect.Right - rightUsed - 26, outputCardRect.Bottom - 25, 26, 20);
                    Move(phoneticUsBtn, outputCardRect.Right - rightUsed - 56, outputCardRect.Bottom - 25, 26, 20);
                    rightUsed += 62;
                }
                if (showSelSpeak)
                {
                    int selBtnW = Math.Clamp(selectedOutputSnippet.Length * 9 + 46, 76, 150);
                    Move(selectionSpeakBtn, outputCardRect.Right - rightUsed - selBtnW, outputCardRect.Bottom - 25, selBtnW, 20);
                    rightUsed += selBtnW + 6;
                }
                if (showPhonetic)
                {
                    Move(phoneticLabel, outputCardRect.X + 10, outputCardRect.Bottom - 24, Math.Max(40, outputCardRect.Width - 18 - rightUsed), 18);
                }
            }
        }

        // Bottom row
        int by = h - 30;
        Move(copyBtn, w - pad - 36, by, 36, 24);
        Move(clearBtn, w - pad - 75, by, 36, 24);
        Move(openBtn, w - pad - 114, by, 36, 24);
        Move(speakOutputBtn, w - pad - 157, by, 40, 24);
        Move(phoneticBtn, w - pad - 200, by, 40, 24);
        Move(statusLabel, pad, by + 3, Math.Max(60, w - pad * 2 - 207), 20);

        PInvoke.InvalidateRect(Handle, (RECT?)null, true);
    }

    static void Move(HWND hwnd, int x, int y, int w, int h)
    {
        if (!hwnd.IsNull) PInvoke.MoveWindow(hwnd, x, y, Math.Max(1, w), Math.Max(1, h), true);
    }

    unsafe void PaintCards()
    {
        var hdc = PInvoke.BeginPaint(Handle, out var ps);
        try
        {
            PInvoke.GetClientRect(Handle, out var cr);
            using var g = Graphics.FromHdc((IntPtr)hdc.Value);
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.Clear(Color.FromArgb(241, 241, 243));
            DrawCard(g, inputCardRect);
            DrawCard(g, outputCardRect);
        }
        finally
        {
            PInvoke.EndPaint(Handle, in ps);
        }
    }

    static void DrawCard(Graphics g, Rectangle rect)
    {
        if (rect.Width < 10 || rect.Height < 10) return;
        using var path = RoundedRect(rect, 10);
        using var fill = new SolidBrush(Color.White);
        using var border = new Pen(Color.FromArgb(214, 216, 220), 1f);
        g.FillPath(fill, path);
        g.DrawPath(border, path);
    }

    static GraphicsPath RoundedRect(Rectangle rect, int radius)
    {
        var path = new GraphicsPath();
        int d = radius * 2;
        path.AddArc(rect.X, rect.Y, d, d, 180, 90);
        path.AddArc(rect.Right - d, rect.Y, d, d, 270, 90);
        path.AddArc(rect.Right - d, rect.Bottom - d, d, d, 0, 90);
        path.AddArc(rect.X, rect.Bottom - d, d, d, 90, 90);
        path.CloseFigure();
        return path;
    }

    void RefreshLanguageUi()
    {
        var srcTitle = TranslationLanguage.SavedSourceTitle;
        var tgtTitle = TranslationLanguage.SavedTargetTitle;
        if (srcTitle == TranslationLanguage.AutoTitle && tgtTitle == TranslationLanguage.AutoTargetTitle)
        {
            PInvoke.SetWindowText(langBtn, "自动 ⇄ 自动 ▾");
        }
        else
        {
            var src = TranslationLanguage.ShortCode(srcTitle);
            var tgt = TranslationLanguage.ShortCode(tgtTitle);
            PInvoke.SetWindowText(langBtn, $"{src} → {tgt} ▾");
        }
    }

    void UpdateModeButtons()
    {
        PInvoke.SetWindowText(modeTransBtn, viewMode == ViewMode.Translation ? "[译文]" : "译文");
        PInvoke.SetWindowText(modeBiBtn, viewMode == ViewMode.Bilingual ? "[对照]" : "对照");
        PInvoke.SetWindowText(modeSrcBtn, viewMode == ViewMode.Source ? "[原文]" : "原文");
        PInvoke.SetWindowText(collapseBtn, inputCollapsed ? "展开" : "收起");
        PInvoke.SetWindowText(pinBtn, pinned ? "已置顶" : "置顶");
    }

    void UpdateActionStates()
    {
        bool hasInput = !string.IsNullOrEmpty(ReadText(inputEdit));
        bool hasOutput = !string.IsNullOrEmpty(lastTranslatedText) || !string.IsNullOrEmpty(ReadText(outputEdit));
        PInvoke.EnableWindow(readInputBtn, hasInput);
        PInvoke.EnableWindow(speakOutputBtn, !running && hasOutput);
        PInvoke.EnableWindow(phoneticBtn, !running && (hasInput || hasOutput));
        PInvoke.EnableWindow(copyBtn, !running && hasOutput);
        PInvoke.EnableWindow(clearBtn, !running && (hasInput || hasOutput));
        PInvoke.EnableWindow(openBtn, !running);
        PInvoke.EnableWindow(langBtn, !running);
        PInvoke.EnableWindow(formatBtn, !running);
        PInvoke.EnableWindow(modelCombo, !running);
        PInvoke.SetWindowText(submitHintLabel, running ? "Ctrl+Enter 取消" : "Enter 翻译 · Shift+Enter 换行");
        UpdateSpeechUi();
    }

    void UpdateSpeechUi()
    {
        if (Handle.IsNull || !PInvoke.IsWindow(Handle)) return;
        var role = SpeechService.ActiveRole;
        PInvoke.SetWindowText(readInputBtn, role == SpeechRole.PanelSource ? "停止" : "朗读");
        PInvoke.SetWindowText(speakOutputBtn, role == SpeechRole.PanelTarget ? "停止" : "朗读");
        if (!string.IsNullOrEmpty(selectedOutputSnippet))
        {
            var clipped = selectedOutputSnippet.Length > 10 ? selectedOutputSnippet[..9] + "…" : selectedOutputSnippet;
            PInvoke.SetWindowText(selectionSpeakBtn, role == SpeechRole.PanelSelection ? "停止朗读" : $"读「{clipped}」");
        }
        bool hasAnyPhonetic = (currentSourcePhonetic != null || currentTargetPhonetic != null) && autoShowPhonetics;
        PInvoke.SetWindowText(phoneticBtn, hasAnyPhonetic ? "隐音标" : "音标");
    }

    void OnSpeechStateChanged()
    {
        if (Current == this) UpdateSpeechUi();
    }

    unsafe void ShowLanguageMenu()
    {
        var menu = PInvoke.CreatePopupMenu();
        AddMenuItem(menu, 1, "自动 ⇄ 自动（中英互译）");
        AddMenuItem(menu, 2, "自动 → 中");
        AddMenuItem(menu, 3, "EN → 中");
        AddMenuItem(menu, 4, "中 → EN");
        AddMenuItem(menu, 5, "日 → 中");
        AddMenuItem(menu, 6, "⇄ 交换源语言和目标语言");
        AddMenuItem(menu, 0, null);

        var srcMenu = PInvoke.CreatePopupMenu();
        var curSrc = TranslationLanguage.SavedSourceTitle;
        for (int i = 0; i < TranslationLanguage.SourceTitles.Length; i++)
        {
            var t = TranslationLanguage.SourceTitles[i];
            var flags = MENU_ITEM_FLAGS.MF_STRING | (t == curSrc ? MENU_ITEM_FLAGS.MF_CHECKED : 0);
            AddMenuItem(srcMenu, (nuint)(1000 + i), t, flags);
        }
        AppendSubmenu(menu, srcMenu, $"源语言（{TranslationLanguage.DisplayName(curSrc)}）");

        var tgtMenu = PInvoke.CreatePopupMenu();
        var curTgt = TranslationLanguage.SavedTargetTitle;
        for (int i = 0; i < TranslationLanguage.TargetTitles.Length; i++)
        {
            var t = TranslationLanguage.TargetTitles[i];
            var flags = MENU_ITEM_FLAGS.MF_STRING | (t == curTgt ? MENU_ITEM_FLAGS.MF_CHECKED : 0);
            AddMenuItem(tgtMenu, (nuint)(2000 + i), t, flags);
        }
        AppendSubmenu(menu, tgtMenu, $"目标语言（{TranslationLanguage.DisplayName(curTgt)}）");

        PInvoke.GetWindowRect(langBtn, out var btnRect);
        PInvoke.SetForegroundWindow(Handle);
        int cmd = PInvoke.TrackPopupMenuEx(menu, 0x0100, btnRect.left, btnRect.bottom, Handle, null);
        PInvoke.DestroyMenu(menu);

        switch (cmd)
        {
            case 1:
                TranslationLanguage.SavedSourceTitle = TranslationLanguage.AutoTitle;
                TranslationLanguage.SavedTargetTitle = TranslationLanguage.AutoTargetTitle;
                break;
            case 2:
                TranslationLanguage.SavedSourceTitle = TranslationLanguage.AutoTitle;
                TranslationLanguage.SavedTargetTitle = "简体中文";
                break;
            case 3:
                TranslationLanguage.SavedSourceTitle = "英语（English）";
                TranslationLanguage.SavedTargetTitle = "简体中文";
                break;
            case 4:
                TranslationLanguage.SavedSourceTitle = "简体中文";
                TranslationLanguage.SavedTargetTitle = "英语（English）";
                break;
            case 5:
                TranslationLanguage.SavedSourceTitle = "日语（日本語）";
                TranslationLanguage.SavedTargetTitle = "简体中文";
                break;
            case 6:
                SwapLanguages();
                return;
            default:
                if (cmd >= 1000 && cmd < 1000 + TranslationLanguage.SourceTitles.Length)
                    TranslationLanguage.SavedSourceTitle = TranslationLanguage.SourceTitles[cmd - 1000];
                else if (cmd >= 2000 && cmd < 2000 + TranslationLanguage.TargetTitles.Length)
                    TranslationLanguage.SavedTargetTitle = TranslationLanguage.TargetTitles[cmd - 2000];
                break;
        }
        RefreshLanguageUi();
    }

    void SwapLanguages()
    {
        var src = TranslationLanguage.SavedSourceTitle;
        var tgtTitle = TranslationLanguage.SavedTargetTitle;
        if (tgtTitle == TranslationLanguage.AutoTargetTitle)
        {
            if (src == TranslationLanguage.AutoTitle)
            {
                TranslationLanguage.SavedSourceTitle = "简体中文";
                TranslationLanguage.SavedTargetTitle = "英语（English）";
            }
            else
            {
                TranslationLanguage.SavedSourceTitle = TranslationLanguage.AutoTitle;
                TranslationLanguage.SavedTargetTitle = src;
            }
        }
        else if (src == TranslationLanguage.AutoTitle)
        {
            var tgt = TranslationLanguage.SavedTarget;
            TranslationLanguage.SavedSourceTitle = tgt.Title;
            var fallback = tgt.Id == TranslationLanguage.DefaultTargetId ? "en" : TranslationLanguage.DefaultTargetId;
            TranslationLanguage.SavedTarget = TranslationLanguage.All.First(l => l.Id == fallback);
        }
        else
        {
            TranslationLanguage.SavedSourceTitle = tgtTitle;
            TranslationLanguage.SavedTargetTitle = src;
        }
        RefreshLanguageUi();
    }

    unsafe void ShowFormatMenu()
    {
        var menu = PInvoke.CreatePopupMenu();
        var all = Enum.GetValues<TranslationFormat>();
        for (int i = 0; i < all.Length; i++)
        {
            var flags = MENU_ITEM_FLAGS.MF_STRING | (all[i] == currentFormat ? MENU_ITEM_FLAGS.MF_CHECKED : 0);
            AddMenuItem(menu, (nuint)(10 + i), all[i].Title(), flags);
        }
        PInvoke.GetWindowRect(formatBtn, out var r);
        PInvoke.SetForegroundWindow(Handle);
        int cmd = PInvoke.TrackPopupMenuEx(menu, 0x0100, r.left, r.bottom, Handle, null);
        PInvoke.DestroyMenu(menu);
        if (cmd >= 10 && cmd < 10 + all.Length)
        {
            currentFormat = all[cmd - 10];
            Program.Settings.TranslationPanelFormat = currentFormat.ToStorageString();
            Program.SaveSettings();
            PInvoke.SetWindowText(formatBtn, currentFormat.InlineTitle());
        }
    }

    void RefreshModelMenu()
    {
        if (modelCombo.IsNull) return;
        PInvoke.SendMessage(modelCombo, CbResetContent, 0, 0);
        var backend = TranslationRouter.ActiveBackend();
        if (backend == null)
        {
            AddComboString(modelCombo, "配置翻译/AI 接口…");
            AddComboString(modelCombo, "翻译接口设置…");
            AddComboString(modelCombo, "AI 接口与整理设置…");
            PInvoke.SendMessage(modelCombo, CbSetCurSel, 0, 0);
            return;
        }
        if (backend.Config != null)
        {
            AddComboString(modelCombo, $"翻译：{backend.Config.Provider.ShortTitle()}");
            if (AiClient.IsConfigured()) AddComboString(modelCombo, "改用 AI 接口翻译");
            AddComboString(modelCombo, "翻译接口设置…");
            AddComboString(modelCombo, "AI 接口与整理设置…");
            PInvoke.SendMessage(modelCombo, CbSetCurSel, 0, 0);
            return;
        }

        var ep = backend.Endpoint!;
        var current = ep.Model.Trim();
        var items = new List<string>();
        if (!string.IsNullOrEmpty(current)) items.Add(current);
        foreach (var m in cachedModels)
        {
            if (!string.IsNullOrWhiteSpace(m) && !items.Contains(m)) items.Add(m);
        }
        if (items.Count == 0)
        {
            AddComboString(modelCombo, "选择模型");
        }
        else
        {
            foreach (var m in items) AddComboString(modelCombo, m);
        }
        AddComboString(modelCombo, "刷新模型列表");
        if (backend.IsDedicated && AiClient.IsConfigured()) AddComboString(modelCombo, "改用 AI 接口翻译");
        AddComboString(modelCombo, "翻译接口设置…");
        AddComboString(modelCombo, "AI 接口与整理设置…");
        PInvoke.SendMessage(modelCombo, CbSetCurSel, 0, 0);
    }

    void PrefetchModelsIfNeeded()
    {
        var backend = TranslationRouter.ActiveBackend();
        if (backend?.Endpoint == null) return;
        var ep = backend.Endpoint;
        var baseUrl = ep.BaseUrl.Trim();
        if (string.IsNullOrEmpty(baseUrl) || (baseUrl == modelsLoadedBase && cachedModels.Count > 0)) return;
        modelCts?.Cancel();
        modelCts = new CancellationTokenSource();
        var ct = modelCts.Token;
        bool allowHttp = backend.AllowHttp;
        _ = Task.Run(async () =>
        {
            try
            {
                var list = await AiClient.ListModelsAsync(ep, ct, allowHttp);
                Program.RunOnUi(() =>
                {
                    if (Current != this) return;
                    cachedModels = list;
                    modelsLoadedBase = baseUrl;
                    RefreshModelMenu();
                });
            }
            catch
            {
            }
        });
    }

    unsafe void OnModelSelectionChanged()
    {
        int sel = (int)PInvoke.SendMessage(modelCombo, CbGetCurSel, 0, 0).Value;
        if (sel < 0) return;
        int len = (int)PInvoke.SendMessage(modelCombo, 0x0149, (nuint)sel, 0).Value; // CB_GETLBTEXTLEN
        if (len <= 0) return;
        var buf = new char[len + 1];
        fixed (char* p = buf)
        {
            PInvoke.SendMessage(modelCombo, 0x0148, (nuint)sel, (nint)p); // CB_GETLBTEXT
        }
        var title = new string(buf, 0, len).Trim();
        if (title is "翻译接口设置…" or "配置翻译/AI 接口…")
        {
            RefreshModelMenu();
            AiSettingsWindow.Open(0);
            return;
        }
        if (title == "AI 接口与整理设置…")
        {
            RefreshModelMenu();
            AiSettingsWindow.Open(1);
            return;
        }
        if (title == "改用 AI 接口翻译")
        {
            Program.Settings.TranslationApiEnabled = false;
            Program.SaveSettings();
            modelsLoadedBase = "";
            cachedModels = [];
            RefreshModelMenu();
            PrefetchModelsIfNeeded();
            SetStatus("已切换为使用 AI 接口翻译");
            return;
        }
        if (title == "刷新模型列表")
        {
            RefreshModelMenu();
            modelsLoadedBase = "";
            PrefetchModelsIfNeeded();
            SetStatus("正在刷新模型列表…");
            return;
        }
        if (title == "选择模型" || title.StartsWith("翻译：", StringComparison.Ordinal))
        {
            RefreshModelMenu();
            return;
        }
        var backend = TranslationRouter.ActiveBackend();
        if (backend != null && backend.IsDedicated && backend.Endpoint != null)
            Program.Settings.TranslationApiModel = title;
        else
            Program.Settings.AiModel = title;
        Program.SaveSettings();
        RefreshModelMenu();
        SetStatus($"已切换模型：{title}");
    }

    void HandleAfterPaste()
    {
        UpdateActionStates();
        if (string.IsNullOrWhiteSpace(ReadText(inputEdit))) return;
        if (Program.Settings.TranslationAutoTranslateOnPaste) StartTranslation();
        else SetStatus("已粘贴 · 按 Enter 或 Ctrl+Enter 翻译");
    }

    void RecognizePastedBitmap(Bitmap bmp)
    {
        ocrCts?.Cancel();
        ocrCts = new CancellationTokenSource();
        var ct = ocrCts.Token;
        SetStatus("正在识别截图中的文字…");
        _ = Task.Run(async () =>
        {
            try
            {
                var lines = await WinOcr.RecognizeAsync(bmp, ct);
                var formatted = WinOcr.FormattedText(lines).Text.Trim();
                Program.RunOnUi(() =>
                {
                    if (Current != this) return;
                    if (string.IsNullOrEmpty(formatted))
                    {
                        SetStatus("未在粘贴的截图中识别出文字");
                        return;
                    }
                    PInvoke.SetWindowText(inputEdit, formatted);
                    UpdateActionStates();
                    SetStatus($"已识别截图文字 · {formatted.Length} 字");
                    if (Program.Settings.TranslationAutoTranslateOnPaste) StartTranslation();
                    else SetStatus($"已识别截图文字 · {formatted.Length} 字 · 按 Enter 翻译");
                });
            }
            catch (Exception ex)
            {
                Program.RunOnUi(() =>
                {
                    if (Current == this) SetStatus("识别失败：" + ex.Message);
                });
            }
            finally
            {
                bmp.Dispose();
            }
        });
    }

    void StartOrCancelTranslation()
    {
        if (running) CancelTranslation();
        else StartTranslation();
    }

    void StartTranslation()
    {
        var text = ReadText(inputEdit);
        if (string.IsNullOrWhiteSpace(text))
        {
            SetStatus("先输入或粘贴要翻译的内容");
            PInvoke.SetFocus(inputEdit);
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

        var target = TranslationLanguage.EffectiveTarget(text);
        var source = TranslationLanguage.SavedSource;
        lastResolvedTarget = target;
        var resolvedFormat = currentFormat == TranslationFormat.Auto ? TranslationFormatHelper.Detect(text) : currentFormat;
        lastOutputFormat = resolvedFormat;
        lastInputText = text;
        lastTranslatedText = "";

        if (viewMode == ViewMode.Source)
        {
            viewMode = ViewMode.Translation;
            LayoutControls();
            UpdateModeButtons();
        }

        translateCts?.Cancel();
        translateCts = new CancellationTokenSource();
        var ct = translateCts.Token;
        int gen = ++generation;
        running = true;
        PInvoke.SetWindowText(outputEdit, "");
        ClearPhonetic();
        UpdateActionStates();
        SetStatus("正在翻译…（按 Ctrl+Enter 取消）");

        _ = Task.Run(async () =>
        {
            try
            {
                var result = await DocumentTranslator.TranslateAsync(
                    text, source, target, resolvedFormat, backend,
                    (cur, total) => Program.RunOnUi(() =>
                    {
                        if (Current == this && running && generation == gen)
                            SetStatus(total > 1 ? $"正在翻译 {cur}/{total} 段…" : "正在翻译…");
                    }),
                    partial => Program.RunOnUi(() =>
                    {
                        if (Current == this && running && generation == gen)
                        {
                            lastTranslatedText = partial;
                            RenderOutputForCurrentMode();
                        }
                    }),
                    ct);
                Program.RunOnUi(() =>
                {
                    if (Current != this || ct.IsCancellationRequested || generation != gen) return;
                    running = false;
                    lastTranslatedText = result;
                    RenderOutputForCurrentMode();
                    UpdateActionStates();
                    SetStatus($"翻译完成 · {resolvedFormat.Title()} · {result.Length} 字");
                    RefreshAutomaticPhonetic(text, result, source, target);
                });
            }
            catch (OperationCanceledException)
            {
            }
            catch (Exception ex)
            {
                Program.RunOnUi(() =>
                {
                    if (Current != this || generation != gen || ct.IsCancellationRequested) return;
                    running = false;
                    UpdateActionStates();
                    SetStatus("翻译失败：" + ex.Message);
                });
            }
        });
    }

    void CancelTranslation()
    {
        translateCts?.Cancel();
        translateCts = null;
        generation++;
        running = false;
        UpdateActionStates();
        SetStatus("已取消翻译");
    }

    void RenderOutputForCurrentMode()
    {
        if (string.IsNullOrEmpty(lastTranslatedText))
        {
            PInvoke.SetWindowText(outputEdit, "");
            selectedOutputSnippet = "";
            LayoutControls();
            UpdateActionStates();
            return;
        }
        string display;
        if (viewMode == ViewMode.Bilingual && !string.IsNullOrEmpty(lastInputText))
        {
            display = BuildBilingualText(
                lastInputText,
                lastTranslatedText,
                autoShowPhonetics ? currentSourcePhonetic : null,
                autoShowPhonetics ? currentTargetPhonetic : null);
        }
        else
        {
            display = lastTranslatedText.Replace("\r\n", "\n").Replace("\n", "\r\n");
        }
        PInvoke.SetWindowText(outputEdit, display);
        selectedOutputSnippet = "";
        LayoutControls();
        UpdateActionStates();
    }

    static string BuildBilingualText(string source, string translated, PhoneticInfo? sourcePhonetic, PhoneticInfo? targetPhonetic)
    {
        static string[] SplitParas(string s)
        {
            var blocks = s.Replace("\r\n", "\n").Split("\n\n", StringSplitOptions.RemoveEmptyEntries)
                .Select(p => p.Trim()).Where(p => p.Length > 0).ToArray();
            if (blocks.Length > 1) return blocks;
            var lines = s.Replace("\r\n", "\n").Split('\n', StringSplitOptions.RemoveEmptyEntries)
                .Select(p => p.Trim()).Where(p => p.Length > 0).ToArray();
            return lines.Length > 0 ? lines : [s.Trim()];
        }
        var src = SplitParas(source);
        var tgt = SplitParas(translated);
        var srcPh = (sourcePhonetic?.DisplaySummary ?? "").Trim();
        var tgtPh = (targetPhonetic?.DisplaySummary ?? "").Trim();

        if (src.Length == 1 && tgt.Length == 1)
        {
            var sb = new StringBuilder();
            sb.AppendLine(src[0].Replace("\n", "\r\n"));
            if (!string.IsNullOrEmpty(srcPh)) sb.AppendLine(srcPh);
            sb.AppendLine();
            sb.Append(tgt[0].Replace("\n", "\r\n"));
            if (!string.IsNullOrEmpty(tgtPh)) sb.Append("\r\n" + tgtPh);
            return sb.ToString();
        }
        if (src.Length == tgt.Length)
        {
            var sb = new StringBuilder();
            for (int i = 0; i < src.Length; i++)
            {
                sb.AppendLine(src[i].Replace("\n", "\r\n"));
                sb.Append(tgt[i].Replace("\n", "\r\n"));
                if (i < src.Length - 1) sb.Append("\r\n\r\n");
            }
            if (!string.IsNullOrEmpty(srcPh)) sb.Append("\r\n\r\n原文注音：" + srcPh);
            if (!string.IsNullOrEmpty(tgtPh)) sb.Append("\r\n译文注音：" + tgtPh);
            return sb.ToString();
        }
        var fallback = new StringBuilder();
        fallback.AppendLine(source.Trim().Replace("\r\n", "\n").Replace("\n", "\r\n"));
        if (!string.IsNullOrEmpty(srcPh)) fallback.AppendLine(srcPh);
        fallback.AppendLine();
        fallback.Append(translated.Trim().Replace("\r\n", "\n").Replace("\n", "\r\n"));
        if (!string.IsNullOrEmpty(tgtPh)) fallback.Append("\r\n" + tgtPh);
        return fallback.ToString();
    }

    void OpenDocument()
    {
        var path = ShowOpenDialog("文本与文档\0*.txt;*.md;*.markdown;*.html;*.htm\0全部文件\0*.*\0\0");
        if (string.IsNullOrEmpty(path)) return;
        try
        {
            var text = File.ReadAllText(path);
            PInvoke.SetWindowText(inputEdit, text.Replace("\r\n", "\n").Replace("\n", "\r\n"));
            PInvoke.SetWindowText(outputEdit, "");
            lastInputText = text;
            lastTranslatedText = "";
            ClearPhonetic();
            if (inputCollapsed)
            {
                inputCollapsed = false;
                LayoutControls();
                UpdateModeButtons();
            }
            var ext = Path.GetExtension(path).ToLowerInvariant();
            currentFormat = ext is ".md" or ".markdown" ? TranslationFormat.Markdown
                : ext is ".html" or ".htm" ? TranslationFormat.Html
                : TranslationFormat.Auto;
            Program.Settings.TranslationPanelFormat = currentFormat.ToStorageString();
            Program.SaveSettings();
            PInvoke.SetWindowText(formatBtn, currentFormat.InlineTitle());
            SetStatus($"已打开 {Path.GetFileName(path)} · {text.Length} 字");
            UpdateActionStates();
            PInvoke.SetFocus(inputEdit);
        }
        catch (Exception ex)
        {
            SetStatus("打开失败：" + ex.Message);
        }
    }

    void CopyOutput()
    {
        var text = viewMode == ViewMode.Bilingual ? ReadText(outputEdit) : (string.IsNullOrEmpty(lastTranslatedText) ? ReadText(outputEdit) : lastTranslatedText);
        if (string.IsNullOrEmpty(text)) return;
        Program.WriteTextToClipboard(text, lastOutputFormat == TranslationFormat.Html && viewMode != ViewMode.Bilingual ? text : null);
        SetStatus("已复制译文");
    }

    void ClearAll()
    {
        if (running) CancelTranslation();
        ocrCts?.Cancel();
        phoneticCts?.Cancel();
        SpeechService.Stop();
        PInvoke.SetWindowText(inputEdit, "");
        PInvoke.SetWindowText(outputEdit, "");
        lastInputText = "";
        lastTranslatedText = "";
        ClearPhonetic();
        SetStatus("");
        UpdateActionStates();
        PInvoke.SetFocus(inputEdit);
    }

    void RefreshAutomaticPhonetic(string sourceText, string translatedText, TranslationLanguage? sourceLang, TranslationLanguage targetLang)
    {
        phoneticCts?.Cancel();
        phoneticCts = new CancellationTokenSource();
        var ct = phoneticCts.Token;
        int gen = ++phoneticGen;
        _ = Task.Run(async () =>
        {
            var pair = await PhoneticService.LookupPairAsync(sourceText, translatedText, sourceLang, targetLang, ct);
            Program.RunOnUi(() =>
            {
                if (Current != this || ct.IsCancellationRequested || gen != phoneticGen) return;
                ApplyPhoneticPair(pair);
            });
        });
    }

    void ToggleOrLookupPhonetic()
    {
        if (currentSourcePhonetic != null || currentTargetPhonetic != null)
        {
            autoShowPhonetics = !autoShowPhonetics;
            LayoutControls();
            if (viewMode == ViewMode.Bilingual && !string.IsNullOrEmpty(lastTranslatedText))
                RenderOutputForCurrentMode();
            UpdateSpeechUi();
            return;
        }
        var src = ReadText(inputEdit).Trim();
        var tgt = (string.IsNullOrEmpty(lastTranslatedText) ? ReadText(outputEdit) : lastTranslatedText).Trim();
        if (string.IsNullOrEmpty(src) && string.IsNullOrEmpty(tgt))
        {
            SetStatus("先输入或翻译内容后再查看音标");
            return;
        }
        if (phoneticLoading) return;
        phoneticLoading = true;
        autoShowPhonetics = true;
        phoneticCts?.Cancel();
        phoneticCts = new CancellationTokenSource();
        var ct = phoneticCts.Token;
        int gen = ++phoneticGen;
        var tgtLang = lastResolvedTarget;
        var srcLang = TranslationLanguage.SavedSource;
        SetStatus("正在生成双边音标与注音…");
        _ = Task.Run(async () =>
        {
            try
            {
                var pair = await PhoneticService.LookupPairAsync(src, tgt, srcLang, tgtLang, ct);
                var resolvedSrc = pair.Source;
                var resolvedTgt = pair.Target;
                if (resolvedSrc == null && !string.IsNullOrEmpty(src))
                    resolvedSrc = await PhoneticService.LookupExplicitAsync(src, srcLang, ct);
                if (resolvedTgt == null && !string.IsNullOrEmpty(tgt))
                    resolvedTgt = await PhoneticService.LookupExplicitAsync(tgt, tgtLang, ct);
                Program.RunOnUi(() =>
                {
                    if (Current != this) return;
                    phoneticLoading = false;
                    if (ct.IsCancellationRequested || gen != phoneticGen) return;
                    if (resolvedSrc != null || resolvedTgt != null)
                    {
                        ApplyPhoneticPair(new BilingualPhonetics(resolvedSrc, resolvedTgt));
                        SetStatus("已生成音标与注音");
                    }
                    else
                    {
                        SetStatus("暂未查到该内容的音标或注音");
                    }
                });
            }
            catch (Exception ex)
            {
                Program.RunOnUi(() =>
                {
                    if (Current != this) return;
                    phoneticLoading = false;
                    if (ct.IsCancellationRequested || gen != phoneticGen) return;
                    SetStatus("获取音标失败：" + ex.Message);
                });
            }
        });
    }

    void ApplyPhoneticPair(BilingualPhonetics pair)
    {
        currentSourcePhonetic = pair.Source;
        currentTargetPhonetic = pair.Target;
        PInvoke.SetWindowText(
            srcPhoneticLabel,
            pair.Source != null && !string.IsNullOrWhiteSpace(pair.Source.DisplaySummary)
                ? $"{pair.Source.SourceLabel}：{pair.Source.DisplaySummary}"
                : "");
        PInvoke.SetWindowText(
            phoneticLabel,
            pair.Target != null && !string.IsNullOrWhiteSpace(pair.Target.DisplaySummary)
                ? $"{pair.Target.SourceLabel}：{pair.Target.DisplaySummary}"
                : "");
        if (viewMode == ViewMode.Bilingual && !string.IsNullOrEmpty(lastTranslatedText))
            RenderOutputForCurrentMode();
        else
            LayoutControls();
        UpdateSpeechUi();
    }

    void ClearPhonetic()
    {
        phoneticCts?.Cancel();
        phoneticGen++;
        selLookupCts?.Cancel();
        selLookupGen++;
        selectedOutputSnippet = "";
        ApplyPhoneticPair(new BilingualPhonetics(null, null));
    }

    void CopySourcePhonetic()
    {
        if (currentSourcePhonetic == null || string.IsNullOrWhiteSpace(currentSourcePhonetic.DisplaySummary)) return;
        Program.WriteTextToClipboard(currentSourcePhonetic.DisplaySummary);
        SetStatus("已复制原文音标");
    }

    void CopyPhonetic()
    {
        if (currentTargetPhonetic == null || string.IsNullOrWhiteSpace(currentTargetPhonetic.DisplaySummary)) return;
        Program.WriteTextToClipboard(currentTargetPhonetic.DisplaySummary);
        SetStatus("已复制译文音标");
    }

    static string? SelectedSlice(HWND edit)
    {
        uint start = 0, end = 0;
        unsafe
        {
            PInvoke.SendMessage(edit, EmGetSel, (nuint)(&start), (nint)(&end));
        }
        if (end <= start) return null;
        var full = ReadText(edit);
        if (start > full.Length || end > full.Length) return null;
        var slice = full[(int)start..(int)end].Trim();
        return string.IsNullOrEmpty(slice) ? null : slice;
    }

    void RefreshOutputSelection()
    {
        var slice = SelectedSlice(outputEdit);
        if (string.IsNullOrEmpty(slice) || slice.Length > 80 || slice.Contains('\n') || slice.Contains('\r'))
        {
            if (!string.IsNullOrEmpty(selectedOutputSnippet))
            {
                selectedOutputSnippet = "";
                selLookupCts?.Cancel();
                LayoutControls();
                UpdateSpeechUi();
            }
            return;
        }
        if (slice == selectedOutputSnippet) return;
        selectedOutputSnippet = slice;
        LayoutControls();
        UpdateSpeechUi();

        if (slice.Length <= 36)
        {
            selLookupCts?.Cancel();
            selLookupCts = new CancellationTokenSource();
            var ct = selLookupCts.Token;
            int gen = ++selLookupGen;
            _ = Task.Run(async () =>
            {
                var info = await PhoneticService.LookupAutomaticAsync(slice, null, ct);
                if (info == null) return;
                Program.RunOnUi(() =>
                {
                    if (Current != this || ct.IsCancellationRequested || gen != selLookupGen || selectedOutputSnippet != slice) return;
                    SetStatus($"「{slice}」{info.SourceLabel}：{info.DisplaySummary}");
                });
            });
        }
    }

    void SpeakSelectionText(string word)
    {
        var trimmed = word.Trim();
        if (string.IsNullOrEmpty(trimmed)) return;
        var cached = PhoneticService.CachedYoudao(trimmed);
        var url = SpeechService.EnglishAccent == "en-GB" ? cached?.UkAudioUrl : cached?.UsAudioUrl;
        SpeechService.Toggle(trimmed, null, SpeechRole.PanelSelection, url);
    }

    void LookupSelectionPhoneticExplicit(string word)
    {
        var trimmed = word.Trim();
        if (string.IsNullOrEmpty(trimmed)) return;
        SetStatus($"正在查询「{trimmed}」音标…");
        _ = Task.Run(async () =>
        {
            var info = await PhoneticService.LookupExplicitAsync(trimmed, null);
            Program.RunOnUi(() =>
            {
                if (Current != this) return;
                SetStatus(info != null ? $"「{trimmed}」{info.SourceLabel}：{info.DisplaySummary}" : $"暂未查到「{trimmed}」的音标");
            });
        });
    }

    void SpeakInput()
    {
        var selected = SelectedSlice(inputEdit);
        var text = selected ?? ReadText(inputEdit).Trim();
        if (string.IsNullOrEmpty(text))
        {
            SetStatus("先输入或粘贴要朗读的内容");
            return;
        }
        var info = currentSourcePhonetic != null && string.Equals(currentSourcePhonetic.Text, text, StringComparison.OrdinalIgnoreCase)
            ? currentSourcePhonetic : null;
        var url = SpeechService.EnglishAccent == "en-GB" ? info?.UkAudioUrl : info?.UsAudioUrl;
        SpeechService.Toggle(text, selected == null ? TranslationLanguage.SavedSource : null, SpeechRole.PanelSource, url);
    }

    void SpeakOutput()
    {
        if (!string.IsNullOrEmpty(selectedOutputSnippet))
        {
            SpeakSelectionText(selectedOutputSnippet);
            return;
        }
        var text = (string.IsNullOrEmpty(lastTranslatedText) ? ReadText(outputEdit) : lastTranslatedText).Trim();
        if (string.IsNullOrEmpty(text))
        {
            SetStatus("还没有可朗读的译文");
            return;
        }
        var info = currentTargetPhonetic != null && string.Equals(currentTargetPhonetic.Text, text, StringComparison.OrdinalIgnoreCase)
            ? currentTargetPhonetic : null;
        var url = SpeechService.EnglishAccent == "en-GB" ? info?.UkAudioUrl : info?.UsAudioUrl;
        SpeechService.Toggle(text, lastResolvedTarget, SpeechRole.PanelTarget, url);
    }

    void SpeakSourcePhoneticUs()
    {
        if (currentSourcePhonetic == null) return;
        SpeechService.Toggle(
            currentSourcePhonetic.Text,
            TranslationLanguage.Resolve("en"),
            SpeechRole.PanelSourcePhoneticUs,
            currentSourcePhonetic.UsAudioUrl,
            "en-US");
    }

    void SpeakSourcePhoneticUk()
    {
        if (currentSourcePhonetic == null) return;
        SpeechService.Toggle(
            currentSourcePhonetic.Text,
            TranslationLanguage.Resolve("en"),
            SpeechRole.PanelSourcePhoneticUk,
            currentSourcePhonetic.UkAudioUrl,
            "en-GB");
    }

    void SpeakPhoneticUs()
    {
        if (currentTargetPhonetic == null) return;
        SpeechService.Toggle(
            currentTargetPhonetic.Text,
            TranslationLanguage.Resolve("en"),
            SpeechRole.PanelPhoneticUs,
            currentTargetPhonetic.UsAudioUrl,
            "en-US");
    }

    void SpeakPhoneticUk()
    {
        if (currentTargetPhonetic == null) return;
        SpeechService.Toggle(
            currentTargetPhonetic.Text,
            TranslationLanguage.Resolve("en"),
            SpeechRole.PanelPhoneticUk,
            currentTargetPhonetic.UkAudioUrl,
            "en-GB");
    }

    unsafe void ShowSpeechOptionsMenu(int x, int y)
    {
        var menu = PInvoke.CreatePopupMenu();
        var curAccent = SpeechService.EnglishAccent;
        AddMenuItem(menu, 1, "美音 (en-US)", MENU_ITEM_FLAGS.MF_STRING | (curAccent == "en-US" ? MENU_ITEM_FLAGS.MF_CHECKED : 0));
        AddMenuItem(menu, 2, "英音 (en-GB)", MENU_ITEM_FLAGS.MF_STRING | (curAccent == "en-GB" ? MENU_ITEM_FLAGS.MF_CHECKED : 0));
        AddMenuItem(menu, 0, null);
        var rate = SpeechService.SavedRate;
        AddMenuItem(menu, 10, "0.8× 慢速", MENU_ITEM_FLAGS.MF_STRING | (Math.Abs(rate - 0.8f) < 0.05f ? MENU_ITEM_FLAGS.MF_CHECKED : 0));
        AddMenuItem(menu, 11, "1.0× 正常", MENU_ITEM_FLAGS.MF_STRING | (Math.Abs(rate - 1.0f) < 0.05f ? MENU_ITEM_FLAGS.MF_CHECKED : 0));
        AddMenuItem(menu, 12, "1.2× 较快", MENU_ITEM_FLAGS.MF_STRING | (Math.Abs(rate - 1.2f) < 0.05f ? MENU_ITEM_FLAGS.MF_CHECKED : 0));

        PInvoke.SetForegroundWindow(Handle);
        int cmd = PInvoke.TrackPopupMenuEx(menu, 0x0100, x, y, Handle, null);
        PInvoke.DestroyMenu(menu);

        switch (cmd)
        {
            case 1: SpeechService.EnglishAccent = "en-US"; SetStatus("英文发音已设为：美音 (en-US)"); break;
            case 2: SpeechService.EnglishAccent = "en-GB"; SetStatus("英文发音已设为：英音 (en-GB)"); break;
            case 10: SpeechService.SavedRate = 0.8f; SetStatus("朗读语速已设为 0.8×"); break;
            case 11: SpeechService.SavedRate = 1.0f; SetStatus("朗读语速已设为 1.0×"); break;
            case 12: SpeechService.SavedRate = 1.2f; SetStatus("朗读语速已设为 1.2×"); break;
        }
    }

    void TogglePin()
    {
        pinned = !pinned;
        Program.Settings.TranslationPanelPinned = pinned;
        Program.SaveSettings();
        PInvoke.SetWindowPos(
            Handle,
            pinned ? new HWND((nint)(-1)) : new HWND((nint)(-2)), // HWND_TOPMOST : HWND_NOTOPMOST
            0, 0, 0, 0,
            SET_WINDOW_POS_FLAGS.SWP_NOMOVE | SET_WINDOW_POS_FLAGS.SWP_NOSIZE);
        UpdateModeButtons();
    }

    void ToggleExpand()
    {
        PInvoke.GetWindowRect(Handle, out var r);
        int curW = r.right - r.left;
        int curH = r.bottom - r.top;
        bool isExpanded = curW >= 580 || curH >= 450;
        int nw = isExpanded ? DefaultW : ExpandedW;
        int nh = isExpanded ? DefaultH : ExpandedH;
        int cx = r.left + curW / 2;
        int cy = r.top + curH / 2;
        var next = ClampToWorkArea(new Rectangle(cx - nw / 2, cy - nh / 2, nw, nh));
        PInvoke.MoveWindow(Handle, next.X, next.Y, next.Width, next.Height, true);
        SaveFrame();
    }

    void SetStatus(string text) => PInvoke.SetWindowText(statusLabel, text);

    static string ReadText(HWND hwnd)
    {
        int len = PInvoke.GetWindowTextLength(hwnd);
        if (len <= 0) return "";
        var buf = new char[len + 1];
        int read = PInvoke.GetWindowText(hwnd, buf);
        return new string(buf, 0, Math.Clamp(read, 0, len));
    }

    unsafe void AddComboString(HWND combo, string text)
    {
        fixed (char* p = text) PInvoke.SendMessage(combo, CbAddString, 0, (nint)p);
    }

    static unsafe void AddMenuItem(HMENU menu, nuint id, string? label, MENU_ITEM_FLAGS flags = MENU_ITEM_FLAGS.MF_STRING)
    {
        if (label == null) { PInvoke.AppendMenu(menu, MENU_ITEM_FLAGS.MF_SEPARATOR, 0, default(PCWSTR)); return; }
        fixed (char* p = label) PInvoke.AppendMenu(menu, flags, id, p);
    }

    static unsafe void AppendSubmenu(HMENU menu, HMENU sub, string label)
    {
        fixed (char* p = label) PInvoke.AppendMenu(menu, MENU_ITEM_FLAGS.MF_POPUP, unchecked((nuint)(long)(IntPtr)sub), p);
    }

    unsafe string? ShowOpenDialog(string filter)
    {
        var fileBuf = new char[1024];
        fixed (char* pFile = fileBuf)
        fixed (char* pFilter = filter)
        {
            var ofn = new OPENFILENAMEW
            {
                lStructSize = (uint)Marshal.SizeOf<OPENFILENAMEW>(),
                hwndOwner = Handle,
                lpstrFilter = pFilter,
                lpstrFile = pFile,
                nMaxFile = (uint)fileBuf.Length,
                Flags = OPEN_FILENAME_FLAGS.OFN_FILEMUSTEXIST | OPEN_FILENAME_FLAGS.OFN_PATHMUSTEXIST,
            };
            if (PInvoke.GetOpenFileName(ref ofn))
            {
                int end = Array.IndexOf(fileBuf, '\0');
                return new string(fileBuf, 0, end < 0 ? fileBuf.Length : end);
            }
        }
        return null;
    }

    void SubclassInputEdit(HWND edit)
    {
        EditOwners[edit] = this;
        var ptr = Marshal.GetFunctionPointerForDelegate(InputEditProcDelegate);
        var prev = PInvoke.SetWindowLongPtr(edit, WINDOW_LONG_PTR_INDEX.GWLP_WNDPROC, ptr);
        EditOriginals[edit] = Marshal.GetDelegateForFunctionPointer<WNDPROC>(prev);
    }

    void SubclassOutputEdit(HWND edit)
    {
        EditOwners[edit] = this;
        var ptr = Marshal.GetFunctionPointerForDelegate(OutputEditProcDelegate);
        var prev = PInvoke.SetWindowLongPtr(edit, WINDOW_LONG_PTR_INDEX.GWLP_WNDPROC, ptr);
        EditOriginals[edit] = Marshal.GetDelegateForFunctionPointer<WNDPROC>(prev);
    }

    static unsafe LRESULT OutputEditWndProc(HWND hwnd, uint msg, WPARAM wParam, LPARAM lParam)
    {
        if (EditOwners.TryGetValue(hwnd, out var owner))
        {
            if (msg == WmContextMenu)
            {
                owner.RefreshOutputSelection();
                var slice = SelectedSlice(hwnd);
                if (!string.IsNullOrEmpty(slice) && slice.Length <= 80 && !slice.Contains('\n') && !slice.Contains('\r'))
                {
                    int sx = (short)(lParam.Value & 0xFFFF);
                    int sy = (short)((lParam.Value >> 16) & 0xFFFF);
                    if (sx == -1 && sy == -1)
                    {
                        PInvoke.GetCursorPos(out var pt);
                        sx = pt.X;
                        sy = pt.Y;
                    }
                    var clipped = slice.Length > 16 ? slice[..14] + "…" : slice;
                    var menu = PInvoke.CreatePopupMenu();
                    AddMenuItem(menu, 1, $"朗读「{clipped}」");
                    AddMenuItem(menu, 2, $"查看「{clipped}」音标");
                    AddMenuItem(menu, 0, null);
                    AddMenuItem(menu, 3, "复制选中");
                    PInvoke.SetForegroundWindow(owner.Handle);
                    int cmd = PInvoke.TrackPopupMenuEx(menu, 0x0100, sx, sy, owner.Handle, null);
                    PInvoke.DestroyMenu(menu);
                    if (cmd == 1) owner.SpeakSelectionText(slice);
                    else if (cmd == 2) owner.LookupSelectionPhoneticExplicit(slice);
                    else if (cmd == 3) Program.WriteTextToClipboard(slice);
                    return default;
                }
            }
            var res = EditOriginals.TryGetValue(hwnd, out var origOut)
                ? PInvoke.CallWindowProc(origOut, hwnd, msg, wParam, lParam)
                : PInvoke.DefWindowProc(hwnd, msg, wParam, lParam);
            if (msg is WmLButtonUp or WmKeyUp)
                owner.RefreshOutputSelection();
            return res;
        }
        return EditOriginals.TryGetValue(hwnd, out var orig)
            ? PInvoke.CallWindowProc(orig, hwnd, msg, wParam, lParam)
            : PInvoke.DefWindowProc(hwnd, msg, wParam, lParam);
    }

    static LRESULT InputEditWndProc(HWND hwnd, uint msg, WPARAM wParam, LPARAM lParam)
    {
        if (EditOwners.TryGetValue(hwnd, out var owner))
        {
            if (msg == WmKeyDown)
            {
                bool ctrl = (PInvoke.GetKeyState(VkControl) & 0x8000) != 0;
                bool shift = (PInvoke.GetKeyState(VkShift) & 0x8000) != 0;
                if ((int)wParam.Value == VkReturn && (ctrl || !shift))
                {
                    owner.StartOrCancelTranslation();
                    return default;
                }
                if (ctrl && (int)wParam.Value == VkV)
                {
                    if (!PInvoke.IsClipboardFormatAvailable(CfUnicodeText) && Program.TryReadClipboardBitmap() is { } bmp)
                    {
                        owner.RecognizePastedBitmap(bmp);
                        return default;
                    }
                }
            }
            if (msg == WmChar && (int)wParam.Value == VkReturn)
            {
                bool ctrl = (PInvoke.GetKeyState(VkControl) & 0x8000) != 0;
                bool shift = (PInvoke.GetKeyState(VkShift) & 0x8000) != 0;
                if (ctrl || !shift) return default;
            }
            if (msg == WmPaste)
            {
                if (!PInvoke.IsClipboardFormatAvailable(CfUnicodeText) && Program.TryReadClipboardBitmap() is { } bmp)
                {
                    owner.RecognizePastedBitmap(bmp);
                    return default;
                }
                var res = PInvoke.CallWindowProc(EditOriginals[hwnd], hwnd, msg, wParam, lParam);
                owner.HandleAfterPaste();
                return res;
            }
            if (msg == WmKeyDown && (PInvoke.GetKeyState(VkControl) & 0x8000) != 0 && (int)wParam.Value == VkV)
            {
                var res = PInvoke.CallWindowProc(EditOriginals[hwnd], hwnd, msg, wParam, lParam);
                owner.HandleAfterPaste();
                return res;
            }
        }
        return EditOriginals.TryGetValue(hwnd, out var orig)
            ? PInvoke.CallWindowProc(orig, hwnd, msg, wParam, lParam)
            : PInvoke.DefWindowProc(hwnd, msg, wParam, lParam);
    }

    public unsafe LRESULT HandleMessage(uint msg, WPARAM wParam, LPARAM lParam)
    {
        switch (msg)
        {
            case WmGetMinMaxInfo:
                var mmi = (MinMaxInfo*)lParam.Value;
                mmi->ptMinTrackSize = new Point(MinW, MinH);
                return default;
            case WmPaint:
                PaintCards();
                return default;
            case WmSize:
                LayoutControls();
                SaveFrame();
                return default;
            case WmMove:
                SaveFrame();
                return default;
            case WmSetFocus:
                if (!inputEdit.IsNull) PInvoke.SetFocus(inputEdit);
                return default;
            case WmCtlColorStatic:
                if ((HWND)lParam.Value == phoneticLabel || (HWND)lParam.Value == srcPhoneticLabel || (HWND)lParam.Value == submitHintLabel)
                {
                    PInvoke.SetBkMode(new HDC((nint)wParam.Value), BACKGROUND_MODE.TRANSPARENT);
                    return new LRESULT((nint)cardBrush.Value);
                }
                PInvoke.SetBkMode(new HDC((nint)wParam.Value), BACKGROUND_MODE.TRANSPARENT);
                return new LRESULT((nint)bgBrush.Value);
            case WmContextMenu:
                var ctxTarget = new HWND((nint)wParam.Value);
                if (ctxTarget == readInputBtn || ctxTarget == speakOutputBtn)
                {
                    int sx = (short)(lParam.Value & 0xFFFF);
                    int sy = (short)((lParam.Value >> 16) & 0xFFFF);
                    if (sx == -1 && sy == -1)
                    {
                        PInvoke.GetWindowRect(ctxTarget, out var wr);
                        sx = wr.left;
                        sy = wr.bottom;
                    }
                    ShowSpeechOptionsMenu(sx, sy);
                    return default;
                }
                break;
            case WmCtlColorEdit:
                PInvoke.SetBkMode(new HDC((nint)wParam.Value), BACKGROUND_MODE.OPAQUE);
                return new LRESULT((nint)cardBrush.Value);
            case WmKeyDown:
                if ((PInvoke.GetKeyState(VkControl) & 0x8000) != 0 && (int)wParam.Value == VkReturn)
                {
                    StartOrCancelTranslation();
                    return default;
                }
                break;
            case WmCommand:
                int id = (int)(wParam.Value & 0xFFFF);
                int code = (int)((wParam.Value >> 16) & 0xFFFF);
                if (id == IdModelCombo && code == 1) { OnModelSelectionChanged(); return default; }
                if (id == (int)PInvoke.GetDlgCtrlID(inputEdit) && code == 0x0300) // EN_CHANGE
                {
                    UpdateActionStates();
                    return default;
                }
                if (code == 0)
                {
                    switch (id)
                    {
                        case IdModeTranslation: viewMode = ViewMode.Translation; LayoutControls(); UpdateModeButtons(); RenderOutputForCurrentMode(); return default;
                        case IdModeBilingual: viewMode = ViewMode.Bilingual; inputCollapsed = false; LayoutControls(); UpdateModeButtons(); RenderOutputForCurrentMode(); return default;
                        case IdModeSource: viewMode = ViewMode.Source; inputCollapsed = false; LayoutControls(); UpdateModeButtons(); return default;
                        case IdCollapse:
                            if (viewMode != ViewMode.Translation) { viewMode = ViewMode.Translation; inputCollapsed = true; }
                            else inputCollapsed = !inputCollapsed;
                            LayoutControls(); UpdateModeButtons(); RenderOutputForCurrentMode();
                            return default;
                        case IdPin: TogglePin(); return default;
                        case IdExpand: ToggleExpand(); return default;
                        case IdLang: ShowLanguageMenu(); return default;
                        case IdAutoPaste:
                            Program.Settings.TranslationAutoTranslateOnPaste = PInvoke.SendMessage(autoPasteCheck, BmGetCheck, 0, 0).Value != 0;
                            Program.SaveSettings();
                            return default;
                        case IdFormat: ShowFormatMenu(); return default;
                        case IdOpen: OpenDocument(); return default;
                        case IdClear: ClearAll(); return default;
                        case IdCopy: CopyOutput(); return default;
                        case IdSpeakInput: SpeakInput(); return default;
                        case IdSpeakOutput: SpeakOutput(); return default;
                        case IdPhonetic: ToggleOrLookupPhonetic(); return default;
                        case IdPhoneticLabel: CopyPhonetic(); return default;
                        case IdPhoneticUs: SpeakPhoneticUs(); return default;
                        case IdPhoneticUk: SpeakPhoneticUk(); return default;
                        case IdSrcPhoneticLabel: CopySourcePhonetic(); return default;
                        case IdSrcPhoneticUs: SpeakSourcePhoneticUs(); return default;
                        case IdSrcPhoneticUk: SpeakSourcePhoneticUk(); return default;
                        case IdSelectionSpeak: SpeakSelectionText(selectedOutputSnippet); return default;
                    }
                }
                return default;
            case WmClose:
                SaveFrame();
                translateCts?.Cancel();
                phoneticCts?.Cancel();
                SpeechService.Stop();
                running = false;
                UpdateActionStates();
                PInvoke.ShowWindow(Handle, SHOW_WINDOW_CMD.SW_HIDE);
                return default;
            case WmDestroy:
                SaveFrame();
                translateCts?.Cancel();
                ocrCts?.Cancel();
                modelCts?.Cancel();
                phoneticCts?.Cancel();
                selLookupCts?.Cancel();
                SpeechService.StateChanged -= OnSpeechStateChanged;
                SpeechService.Stop();
                EditOwners.Remove(inputEdit);
                EditOriginals.Remove(inputEdit);
                EditOwners.Remove(outputEdit);
                EditOriginals.Remove(outputEdit);
                if (Current == this) Current = null;
                if (!bgBrush.IsNull) PInvoke.DeleteObject(bgBrush);
                if (!cardBrush.IsNull) PInvoke.DeleteObject(cardBrush);
                fontUi?.Dispose();
                fontText?.Dispose();
                return default;
        }
        return PInvoke.DefWindowProc(Handle, msg, wParam, lParam);
    }
}
