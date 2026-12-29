using System.Drawing;
using System.Runtime.InteropServices;
using Windows.Win32;
using Windows.Win32.Foundation;
using Windows.Win32.Graphics.Dwm;
using Windows.Win32.Graphics.Gdi;
using Windows.Win32.UI.Input.KeyboardAndMouse;
using Windows.Win32.UI.WindowsAndMessaging;

namespace Tietu;

enum HotkeyAction
{
    Pin = 1,
    Capture = 2,
    CaptureBlock = 12,
    CaptureScreen = 7,
    Record = 8,
    PassThrough = 3,
    OpacityDown = 4,
    OpacityUp = 5,
    ToggleHidden = 6,
    QuickNote = 9,
    CollectToNote = 10,
    TranslatePanel = 11,
}

sealed class HotkeyBinding
{
    public bool Enabled { get; set; } = true;
    public uint Modifiers { get; set; } // MOD_ALT=1, MOD_CONTROL=2, MOD_SHIFT=4, MOD_WIN=8
    public uint Vk { get; set; }
}

static class HotkeyManager
{
    public static readonly HotkeyAction[] AllActions =
    [
        HotkeyAction.Pin,
        HotkeyAction.Capture,
        HotkeyAction.CaptureBlock,
        HotkeyAction.CaptureScreen,
        HotkeyAction.Record,
        HotkeyAction.PassThrough,
        HotkeyAction.OpacityDown,
        HotkeyAction.OpacityUp,
        HotkeyAction.ToggleHidden,
        HotkeyAction.QuickNote,
        HotkeyAction.CollectToNote,
        HotkeyAction.TranslatePanel,
    ];

    public static readonly HashSet<HotkeyAction> FailedActions = [];
    static bool suspended;

    public static string TitleOf(HotkeyAction action) => action switch
    {
        HotkeyAction.Pin => "贴上最近的图片",
        HotkeyAction.Capture => "截图（整窗或框选）",
        HotkeyAction.CaptureBlock => "区块截图（分栏与卡片）",
        HotkeyAction.CaptureScreen => "截取整个屏幕",
        HotkeyAction.Record => "开始或停止录制屏幕",
        HotkeyAction.PassThrough => "鼠标穿透",
        HotkeyAction.OpacityDown => "降低透明度",
        HotkeyAction.OpacityUp => "提高透明度",
        HotkeyAction.ToggleHidden => "隐藏或显示全部贴图",
        HotkeyAction.QuickNote => "打开或隐藏速记",
        HotkeyAction.CollectToNote => "复制选中内容记到速记",
        HotkeyAction.TranslatePanel => "打开或隐藏翻译面板",
        _ => "",
    };

    public static HotkeyBinding DefaultBinding(HotkeyAction action)
    {
        const uint mod = 0x0002 | 0x0004; // Ctrl + Shift
        uint vk = action switch
        {
            HotkeyAction.Pin => (uint)'V',
            HotkeyAction.Capture => (uint)'A',
            HotkeyAction.CaptureBlock => (uint)'2',
            HotkeyAction.CaptureScreen => (uint)'3',
            HotkeyAction.Record => (uint)'R',
            HotkeyAction.PassThrough => (uint)'T',
            HotkeyAction.OpacityDown => 0xDB, // [
            HotkeyAction.OpacityUp => 0xDD,   // ]
            HotkeyAction.ToggleHidden => 0xDC,// \
            HotkeyAction.QuickNote => (uint)'N',
            HotkeyAction.CollectToNote => (uint)'K',
            HotkeyAction.TranslatePanel => (uint)'F',
            _ => 0,
        };
        return new HotkeyBinding { Enabled = true, Modifiers = mod, Vk = vk };
    }

    public static HotkeyBinding? GetBinding(HotkeyAction action)
    {
        if (Program.Settings.Hotkeys.TryGetValue((int)action, out var saved))
            return saved.Enabled ? saved : null;
        return DefaultBinding(action);
    }

    public static string DisplayOf(HotkeyAction action)
    {
        var b = GetBinding(action);
        return b == null ? "未设置" : FormatBinding(b.Modifiers, b.Vk);
    }

    public static string FormatBinding(uint modifiers, uint vk)
    {
        var parts = new List<string>();
        if ((modifiers & 0x0002) != 0) parts.Add("Ctrl");
        if ((modifiers & 0x0001) != 0) parts.Add("Alt");
        if ((modifiers & 0x0004) != 0) parts.Add("Shift");
        if ((modifiers & 0x0008) != 0) parts.Add("Win");
        parts.Add(VkName(vk));
        return string.Join("+", parts);
    }

    public static string VkName(uint vk) => vk switch
    {
        >= 0x30 and <= 0x39 => ((char)vk).ToString(),
        >= 0x41 and <= 0x5A => ((char)vk).ToString(),
        >= 0x70 and <= 0x83 => $"F{vk - 0x70 + 1}",
        0xDB => "[",
        0xDD => "]",
        0xDC => "\\",
        0xBA => ";",
        0xDE => "'",
        0xBC => ",",
        0xBE => ".",
        0xBF => "/",
        0xC0 => "`",
        0xBD => "-",
        0xBB => "=",
        0x20 => "Space",
        0x0D => "Enter",
        _ => $"Key{vk}",
    };

    public static bool IsFunctionKey(uint vk) => vk is >= 0x70 and <= 0x83;

    public static void Suspend()
    {
        suspended = true;
        UnregisterAll();
    }

    public static void Resume()
    {
        suspended = false;
        RegisterAll();
    }

    public static void UnregisterAll()
    {
        if (Program.MessageWindow.IsNull) return;
        foreach (var action in AllActions)
        {
            PInvoke.UnregisterHotKey(Program.MessageWindow, (int)action);
        }
    }

    public static void RegisterAll()
    {
        UnregisterAll();
        FailedActions.Clear();
        if (suspended || Program.MessageWindow.IsNull) return;
        foreach (var action in AllActions)
        {
            var b = GetBinding(action);
            if (b == null) continue;
            var mod = (HOT_KEY_MODIFIERS)(b.Modifiers | 0x4000u); // MOD_NOREPEAT
            if (!PInvoke.RegisterHotKey(Program.MessageWindow, (int)action, mod, b.Vk))
            {
                FailedActions.Add(action);
            }
        }
    }

    public static (bool Ok, string Message) SetBinding(HotkeyAction action, HotkeyBinding? binding)
    {
        if (binding != null)
        {
            if (binding.Modifiers == 0 && !IsFunctionKey(binding.Vk))
                return (false, "请带上 Ctrl、Alt、Shift 或 Win 修饰键，或直接使用 F1–F12");
            foreach (var other in AllActions)
            {
                if (other == action) continue;
                var ob = GetBinding(other);
                if (ob != null && ob.Modifiers == binding.Modifiers && ob.Vk == binding.Vk)
                    return (false, $"{FormatBinding(binding.Modifiers, binding.Vk)} 已经用于「{TitleOf(other)}」");
            }
            Program.Settings.Hotkeys[(int)action] = binding;
        }
        else
        {
            Program.Settings.Hotkeys[(int)action] = new HotkeyBinding { Enabled = false };
        }
        Program.SaveSettings();
        suspended = false;
        RegisterAll();
        if (binding != null && FailedActions.Contains(action))
            return (true, $"「{FormatBinding(binding.Modifiers, binding.Vk)}」未注册成功，可能与其他软件冲突");
        return (true, binding == null ? $"已清除「{TitleOf(action)}」的快捷键" : $"「{TitleOf(action)}」已改为 {FormatBinding(binding.Modifiers, binding.Vk)}");
    }

    public static void ResetDefaults()
    {
        Program.Settings.Hotkeys.Clear();
        Program.SaveSettings();
        suspended = false;
        RegisterAll();
    }
}

/// <summary>接口与翻译设置窗口：支持「翻译接口」（独立各种翻译 API）与「AI 接口与整理」双页签，翻译优先用翻译接口、未配时降级用 AI 接口。</summary>
sealed class AiSettingsWindow
{
    const uint WmDestroy = 0x0002;
    const uint WmCommand = 0x0111;
    const uint WmCtlColorStatic = 0x0138;
    const uint WmSetFont = 0x0030;
    const uint CbAddString = 0x0143;
    const uint CbResetContent = 0x014B;
    const uint CbSetCurSel = 0x014E;
    const uint CbGetCurSel = 0x0147;
    const uint BmGetCheck = 0x00F0;
    const uint BmSetCheck = 0x00F1;

    const int IdTabTrans = 200;
    const int IdTabAi = 201;

    // Translation tab IDs
    const int IdTransEnable = 210;
    const int IdTransProvider = 211;
    const int IdTransPreset = 212;
    const int IdTransFetchModels = 213;
    const int IdTransTest = 214;
    const int IdTransClear = 215;

    // AI tab IDs
    const int IdPreset = 101;
    const int IdFetchModels = 102;
    const int IdResetInstruction = 103;
    const int IdTestConnection = 104;
    const int IdSave = 1;
    const int IdCancel = 2;

    public HWND Handle { get; }
    public static AiSettingsWindow? Current;

    readonly HWND tabTransBtn, tabAiBtn;
    readonly List<HWND> transControls = [];
    readonly List<HWND> aiControls = [];
    readonly Dictionary<TranslationProviderKind, TranslationConfig> providerDrafts = [];
    TranslationProviderKind activeDraftProvider = TranslationProviderKind.DeepL;
    int activeTab = 1;
    bool initializing = true;

    // Translation tab controls
    readonly HWND transEnableCheck, transProviderCombo;
    readonly HWND transUrlLabel, transUrlEdit, transPresetCombo;
    readonly HWND transKeyLabel, transKeyEdit;
    readonly HWND transExtraLabel, transModelCombo, transFetchButton, transSecretEdit, transRegionEdit;
    readonly HWND transAllowHttpCheck, transStatusLabel, transTestButton, transClearButton;

    // AI tab controls
    readonly HWND presetCombo;
    readonly HWND endpointEdit;
    readonly HWND keyEdit;
    readonly HWND modelCombo;
    readonly HWND fetchButton;
    readonly HWND imageModeCombo;
    readonly HWND allowHttpCheck;
    readonly HWND instructionEdit;
    readonly HWND statusLabel;
    readonly HWND testButton;

    IDisposable? font;
    nint fontHandle;
    HBRUSH bgBrush;
    CancellationTokenSource? taskCts;

    AiSettingsWindow(int initialTab)
    {
        int screenW = Math.Max(800, PInvoke.GetSystemMetrics(SYSTEM_METRICS_INDEX.SM_CXSCREEN));
        int screenH = Math.Max(600, PInvoke.GetSystemMetrics(SYSTEM_METRICS_INDEX.SM_CYSCREEN));
        int width = 580;
        int height = 530;
        int x = (screenW - width) / 2;
        int y = (screenH - height) / 2;

        Handle = Program.CreateRawWindow(
            WINDOW_EX_STYLE.WS_EX_TOPMOST,
            "TietuWindow",
            "接口与翻译设置",
            WINDOW_STYLE.WS_POPUP | WINDOW_STYLE.WS_CAPTION | WINDOW_STYLE.WS_SYSMENU,
            x, y, width, height,
            HWND.Null);
        Current = this;
        WinWindowStyling.ApplyModernFrame(Handle);
        bgBrush = PInvoke.CreateSolidBrush(new COLORREF(0x00F5F5F5));

        try
        {
            var f = PInvoke.CreateFont(-14, 0, 0, 0, 400, 0, 0, 0, 1, 0, 0, 0, 0, "Microsoft YaHei UI");
            font = f;
            fontHandle = f.DangerousGetHandle();
        }
        catch
        {
        }

        var settings = Program.Settings;
        int lx = 18;
        int fx = 114;
        int fw = width - fx - 18;

        tabTransBtn = AddButton("翻译接口", IdTabTrans, 18, 12, 110, 28);
        tabAiBtn = AddButton("AI 接口与整理", IdTabAi, 134, 12, 130, 28);

        int yOff = 54;

        // ---------- Tab 0: Translation API ----------
        transEnableCheck = Program.CreateControl(
            Handle, "BUTTON",
            "启用单独的翻译接口（优先使用；未启用或留空时自动降级用 AI 接口）",
            WINDOW_STYLE.WS_CHILD | WINDOW_STYLE.WS_VISIBLE | WINDOW_STYLE.WS_TABSTOP | (WINDOW_STYLE)0x0003u,
            lx, yOff, width - 36, 24, IdTransEnable);
        ApplyFont(transEnableCheck);
        PInvoke.SendMessage(transEnableCheck, BmSetCheck, (nuint)(settings.TranslationApiEnabled ? 1 : 0), 0);
        transControls.Add(transEnableCheck);

        transControls.Add(AddLabel("服务类型", lx, yOff + 36, 88));
        transProviderCombo = AddCombo(fx, yOff + 32, fw, dropList: true, IdTransProvider);
        foreach (var k in TranslationProviderExtensions.All) AddComboItem(transProviderCombo, k.Title());
        var curKind = TranslationProviderExtensions.Parse(settings.TranslationApiProvider);
        activeDraftProvider = curKind;
        providerDrafts[curKind] = TranslationRouter.CurrentConfig();
        int curKindIdx = Array.IndexOf(TranslationProviderExtensions.All, curKind);
        PInvoke.SendMessage(transProviderCombo, CbSetCurSel, (nuint)Math.Max(0, curKindIdx), 0);
        transControls.Add(transProviderCombo);

        transUrlLabel = AddLabel("接口地址", lx, yOff + 72, 88);
        transControls.Add(transUrlLabel);
        transUrlEdit = AddEdit(fx, yOff + 68, fw - 116, settings.TranslationApiEndpoint, password: false, multiline: false);
        transControls.Add(transUrlEdit);
        transPresetCombo = AddCombo(fx + fw - 110, yOff + 68, 110, dropList: true, IdTransPreset);
        AddComboItem(transPresetCombo, "常用服务");
        foreach (var p in AiEndpoint.Presets) AddComboItem(transPresetCombo, p.Name);
        PInvoke.SendMessage(transPresetCombo, CbSetCurSel, 0, 0);
        transControls.Add(transPresetCombo);

        transKeyLabel = AddLabel("API Key", lx, yOff + 108, 88);
        transControls.Add(transKeyLabel);
        transKeyEdit = AddEdit(fx, yOff + 104, fw, settings.TranslationApiKey, password: true, multiline: false);
        transControls.Add(transKeyEdit);

        transExtraLabel = AddLabel("模型", lx, yOff + 144, 88);
        transControls.Add(transExtraLabel);
        transModelCombo = AddCombo(fx, yOff + 140, fw - 116, dropList: false, 216);
        PInvoke.SetWindowText(transModelCombo, settings.TranslationApiModel);
        transControls.Add(transModelCombo);
        transFetchButton = AddButton("获取模型列表", IdTransFetchModels, fx + fw - 110, yOff + 139, 110, 26);
        transControls.Add(transFetchButton);
        var savedSecret = curKind is TranslationProviderKind.Baidu or TranslationProviderKind.Youdao ? settings.TranslationApiSecret : "";
        var savedRegion = curKind == TranslationProviderKind.Azure ? settings.TranslationApiSecret : "";
        transSecretEdit = AddEdit(fx, yOff + 140, fw, savedSecret, password: true, multiline: false);
        transControls.Add(transSecretEdit);
        transRegionEdit = AddEdit(fx, yOff + 140, fw, savedRegion, password: false, multiline: false);
        transControls.Add(transRegionEdit);

        transControls.Add(AddLabel("网络", lx, yOff + 180, 88));
        transAllowHttpCheck = Program.CreateControl(
            Handle, "BUTTON",
            "允许 HTTP 明文接口（自建 DeepLX / 内网服务等）",
            WINDOW_STYLE.WS_CHILD | WINDOW_STYLE.WS_VISIBLE | WINDOW_STYLE.WS_TABSTOP | (WINDOW_STYLE)0x0003u,
            fx, yOff + 178, fw, 24, 217);
        ApplyFont(transAllowHttpCheck);
        PInvoke.SendMessage(transAllowHttpCheck, BmSetCheck, (nuint)(settings.TranslationApiAllowHttp ? 1 : 0), 0);
        transControls.Add(transAllowHttpCheck);

        transStatusLabel = Program.CreateRawWindow(
            (WINDOW_EX_STYLE)0, "STATIC", "",
            WINDOW_STYLE.WS_CHILD | WINDOW_STYLE.WS_VISIBLE,
            lx, 336, width - 36, 78, Handle);
        ApplyFont(transStatusLabel);
        transControls.Add(transStatusLabel);

        transTestButton = AddButton("测试翻译", IdTransTest, lx, 434, 96, 30);
        transClearButton = AddButton("清空配置", IdTransClear, lx + 104, 434, 96, 30);
        transControls.Add(transTestButton);
        transControls.Add(transClearButton);

        // ---------- Tab 1: AI API ----------
        aiControls.Add(AddLabel("接口地址", lx, yOff + 4, 88));
        endpointEdit = AddEdit(fx, yOff, fw - 116, settings.AiEndpoint, password: false, multiline: false);
        aiControls.Add(endpointEdit);
        presetCombo = AddCombo(fx + fw - 110, yOff, 110, dropList: true, IdPreset);
        AddComboItem(presetCombo, "常用服务");
        foreach (var p in AiEndpoint.Presets) AddComboItem(presetCombo, p.Name);
        PInvoke.SendMessage(presetCombo, CbSetCurSel, 0, 0);
        aiControls.Add(presetCombo);

        aiControls.Add(AddLabel("API Key", lx, yOff + 38, 88));
        keyEdit = AddEdit(fx, yOff + 34, fw, settings.AiKey, password: true, multiline: false);
        aiControls.Add(keyEdit);

        aiControls.Add(AddLabel("模型", lx, yOff + 72, 88));
        modelCombo = AddCombo(fx, yOff + 68, fw - 116, dropList: false, 105);
        PInvoke.SetWindowText(modelCombo, settings.AiModel);
        aiControls.Add(modelCombo);
        fetchButton = AddButton("获取模型列表", IdFetchModels, fx + fw - 110, yOff + 67, 110, 26);
        aiControls.Add(fetchButton);

        aiControls.Add(AddLabel("图片模式", lx, yOff + 106, 88));
        imageModeCombo = AddCombo(fx, yOff + 102, fw, dropList: true, 106);
        AddComboItem(imageModeCombo, "把图片发给模型（模型要能识图）");
        AddComboItem(imageModeCombo, "只发图片里识别出的文字");
        PInvoke.SendMessage(imageModeCombo, CbSetCurSel, (nuint)(settings.AiSendImages ? 0 : 1), 0);
        aiControls.Add(imageModeCombo);

        aiControls.Add(AddLabel("网络", lx, yOff + 140, 88));
        allowHttpCheck = Program.CreateControl(
            Handle, "BUTTON",
            "允许 HTTP 明文接口（内网服务等，注意会明文传输）",
            WINDOW_STYLE.WS_CHILD | WINDOW_STYLE.WS_VISIBLE | WINDOW_STYLE.WS_TABSTOP | (WINDOW_STYLE)0x0003u,
            fx, yOff + 138, fw, 24, 107);
        ApplyFont(allowHttpCheck);
        PInvoke.SendMessage(allowHttpCheck, BmSetCheck, (nuint)(settings.AiAllowHttp ? 1 : 0), 0);
        aiControls.Add(allowHttpCheck);

        aiControls.Add(AddLabel("默认整理要求", lx, yOff + 174, 92));
        instructionEdit = AddEdit(fx, yOff + 172, fw, settings.AiInstruction, password: false, multiline: true);
        PInvoke.MoveWindow(instructionEdit, fx, yOff + 172, fw, 96, false);
        aiControls.Add(instructionEdit);
        aiControls.Add(AddButton("恢复默认要求", IdResetInstruction, fx, yOff + 274, 110, 24));

        statusLabel = Program.CreateRawWindow(
            (WINDOW_EX_STYLE)0, "STATIC",
            "接口兼容 OpenAI /chat/completions；内网 HTTP 接口请勾选「允许 HTTP 明文接口」。",
            WINDOW_STYLE.WS_CHILD | WINDOW_STYLE.WS_VISIBLE,
            lx, 366, width - 36, 48, Handle);
        ApplyFont(statusLabel);
        aiControls.Add(statusLabel);

        testButton = AddButton("测试连接", IdTestConnection, lx, 434, 96, 30);
        aiControls.Add(testButton);

        // Shared Cancel & Save buttons
        AddButton("取消", IdCancel, width - 196, 434, 84, 30);
        AddButton("保存", IdSave, width - 102, 434, 84, 30);

        SwitchTab(initialTab);
        initializing = false;
        PInvoke.ShowWindow(Handle, SHOW_WINDOW_CMD.SW_SHOW);
        PInvoke.SetForegroundWindow(Handle);
    }

    public static void Open(int initialTab = 1)
    {
        if (Current != null)
        {
            Current.SwitchTab(initialTab);
            PInvoke.ShowWindow(Current.Handle, SHOW_WINDOW_CMD.SW_SHOW);
            PInvoke.SetForegroundWindow(Current.Handle);
            return;
        }
        new AiSettingsWindow(initialTab);
    }

    void SwitchTab(int tab)
    {
        activeTab = tab == 0 ? 0 : 1;
        PInvoke.SetWindowText(tabTransBtn, activeTab == 0 ? "[翻译接口]" : "翻译接口");
        PInvoke.SetWindowText(tabAiBtn, activeTab == 1 ? "[AI 接口与整理]" : "AI 接口与整理");

        foreach (var h in transControls) PInvoke.ShowWindow(h, activeTab == 0 ? SHOW_WINDOW_CMD.SW_SHOW : SHOW_WINDOW_CMD.SW_HIDE);
        foreach (var h in aiControls) PInvoke.ShowWindow(h, activeTab == 1 ? SHOW_WINDOW_CMD.SW_SHOW : SHOW_WINDOW_CMD.SW_HIDE);

        if (activeTab == 0) UpdateTranslationProviderUi(resetHint: true);
        PInvoke.SetFocus(activeTab == 0 ? transUrlEdit : endpointEdit);
    }

    TranslationProviderKind SelectedTranslationProvider()
    {
        int idx = (int)PInvoke.SendMessage(transProviderCombo, CbGetCurSel, 0, 0).Value;
        return idx >= 0 && idx < TranslationProviderExtensions.All.Length
            ? TranslationProviderExtensions.All[idx]
            : TranslationProviderKind.DeepL;
    }

    void UpdateTranslationProviderUi(bool resetHint)
    {
        if (activeTab != 0) return;
        var kind = SelectedTranslationProvider();
        bool isOpenAi = kind == TranslationProviderKind.OpenAI;
        bool isBaiduOrYoudao = kind is TranslationProviderKind.Baidu or TranslationProviderKind.Youdao;
        bool isAzure = kind == TranslationProviderKind.Azure;
        bool fullUrlWidth = !isOpenAi;

        PInvoke.ShowWindow(transPresetCombo, isOpenAi ? SHOW_WINDOW_CMD.SW_SHOW : SHOW_WINDOW_CMD.SW_HIDE);
        int fx = 114;
        int fw = 580 - fx - 18;
        int yOff = 54;
        PInvoke.MoveWindow(transUrlEdit, fx, yOff + 68, fullUrlWidth ? fw : fw - 116, 24, true);

        PInvoke.ShowWindow(transModelCombo, isOpenAi ? SHOW_WINDOW_CMD.SW_SHOW : SHOW_WINDOW_CMD.SW_HIDE);
        PInvoke.ShowWindow(transFetchButton, isOpenAi ? SHOW_WINDOW_CMD.SW_SHOW : SHOW_WINDOW_CMD.SW_HIDE);
        PInvoke.ShowWindow(transSecretEdit, isBaiduOrYoudao ? SHOW_WINDOW_CMD.SW_SHOW : SHOW_WINDOW_CMD.SW_HIDE);
        PInvoke.ShowWindow(transRegionEdit, isAzure ? SHOW_WINDOW_CMD.SW_SHOW : SHOW_WINDOW_CMD.SW_HIDE);
        PInvoke.ShowWindow(transExtraLabel, (isOpenAi || isBaiduOrYoudao || isAzure) ? SHOW_WINDOW_CMD.SW_SHOW : SHOW_WINDOW_CMD.SW_HIDE);

        switch (kind)
        {
            case TranslationProviderKind.OpenAI:
                PInvoke.SetWindowText(transKeyLabel, "API Key");
                PInvoke.SetWindowText(transExtraLabel, "模型");
                break;
            case TranslationProviderKind.Baidu:
                PInvoke.SetWindowText(transKeyLabel, "App ID");
                PInvoke.SetWindowText(transExtraLabel, "密钥");
                break;
            case TranslationProviderKind.Youdao:
                PInvoke.SetWindowText(transKeyLabel, "应用 ID");
                PInvoke.SetWindowText(transExtraLabel, "应用密钥");
                break;
            case TranslationProviderKind.Azure:
                PInvoke.SetWindowText(transKeyLabel, "API Key");
                PInvoke.SetWindowText(transExtraLabel, "区域(可选)");
                break;
            default:
                PInvoke.SetWindowText(transKeyLabel, "API Key");
                break;
        }

        if (resetHint)
        {
            string hint = kind switch
            {
                TranslationProviderKind.OpenAI => "填写兼容 OpenAI 的独立翻译接口地址、Key（本机模型可留空）和模型。",
                TranslationProviderKind.DeepL => "填写 DeepL Auth Key（:fx 结尾自动走免费版，地址留空即可）。",
                TranslationProviderKind.Azure => "填写 Azure Translator Key，区域可选（如 eastasia），地址留空默认官方端点。",
                TranslationProviderKind.Google => "填写 Google Cloud Translation v2 API Key，地址留空默认官方端点。",
                TranslationProviderKind.Baidu => "填写百度翻译开放平台的 App ID 与密钥，地址留空默认官方端点。",
                TranslationProviderKind.Youdao => "填写有道智云的应用 ID（appKey）与应用密钥，地址留空默认官方端点。",
                TranslationProviderKind.CustomRest => "填写自建 DeepLX / LibreTranslate 地址（如 http://127.0.0.1:1188/translate），无鉴权 Key 可留空。",
                _ => "",
            };
            ShowTransStatus(hint + "\n配置并启用后优先使用这里；未启用或留空时自动降级使用「AI 接口与整理」。");
        }
    }

    TranslationConfig DraftTranslationConfig(TranslationProviderKind? kindOverride = null)
    {
        var kind = kindOverride ?? SelectedTranslationProvider();
        string secret = kind == TranslationProviderKind.Azure
            ? ReadText(transRegionEdit)
            : (kind is TranslationProviderKind.Baidu or TranslationProviderKind.Youdao ? ReadText(transSecretEdit) : "");
        return new TranslationConfig
        {
            Provider = kind,
            BaseUrl = ReadText(transUrlEdit),
            ApiKey = ReadText(transKeyEdit),
            SecretOrRegion = secret,
            Model = ReadText(transModelCombo),
            AllowHttp = PInvoke.SendMessage(transAllowHttpCheck, BmGetCheck, 0, 0).Value != 0,
        };
    }

    void ApplyTranslationDraft(TranslationConfig cfg)
    {
        bool prevInit = initializing;
        initializing = true;
        try
        {
            PInvoke.SetWindowText(transUrlEdit, cfg.BaseUrl);
            PInvoke.SetWindowText(transKeyEdit, cfg.ApiKey);
            PInvoke.SetWindowText(transModelCombo, cfg.Model);
            PInvoke.SetWindowText(transSecretEdit, cfg.Provider is TranslationProviderKind.Baidu or TranslationProviderKind.Youdao ? cfg.SecretOrRegion : "");
            PInvoke.SetWindowText(transRegionEdit, cfg.Provider == TranslationProviderKind.Azure ? cfg.SecretOrRegion : "");
            PInvoke.SendMessage(transAllowHttpCheck, BmSetCheck, (nuint)(cfg.AllowHttp ? 1 : 0), 0);
        }
        finally
        {
            initializing = prevInit;
        }
    }

    void ShowTransStatus(string message) => PInvoke.SetWindowText(transStatusLabel, message);

    void FetchTranslationModels()
    {
        var cfg = DraftTranslationConfig();
        if (string.IsNullOrWhiteSpace(cfg.BaseUrl)) { ShowTransStatus("先填接口地址"); return; }
        taskCts?.Cancel();
        taskCts = new CancellationTokenSource();
        var ct = taskCts.Token;
        PInvoke.EnableWindow(transFetchButton, false);
        ShowTransStatus("正在获取模型列表…");
        _ = Task.Run(async () =>
        {
            try
            {
                var models = await AiClient.ListModelsAsync(cfg.ToAiEndpoint(), ct, cfg.AllowHttp);
                Program.RunOnUi(() =>
                {
                    if (Current != this) return;
                    PInvoke.EnableWindow(transFetchButton, true);
                    var cur = ReadText(transModelCombo);
                    PInvoke.SendMessage(transModelCombo, CbResetContent, 0, 0);
                    foreach (var m in models) AddComboItem(transModelCombo, m);
                    if (!string.IsNullOrEmpty(cur)) PInvoke.SetWindowText(transModelCombo, cur);
                    else if (models.Count > 0) PInvoke.SetWindowText(transModelCombo, models[0]);
                    ShowTransStatus(models.Count == 0
                        ? "这个服务没有返回模型列表，请手动填写模型名"
                        : $"找到 {models.Count} 个模型，点模型框右侧箭头选择");
                });
            }
            catch (Exception ex)
            {
                Program.RunOnUi(() =>
                {
                    if (Current != this) return;
                    PInvoke.EnableWindow(transFetchButton, true);
                    ShowTransStatus("获取模型失败：" + ex.Message);
                });
            }
        });
    }

    void TestTranslationConnection()
    {
        var cfg = DraftTranslationConfig();
        if (!cfg.IsConfigured)
        {
            ShowTransStatus("请先填写该翻译服务所需的必填字段");
            return;
        }
        taskCts?.Cancel();
        taskCts = new CancellationTokenSource();
        var ct = taskCts.Token;
        PInvoke.EnableWindow(transTestButton, false);
        ShowTransStatus($"正在测试「{cfg.Provider.ShortTitle()}」翻译…");
        var started = DateTime.UtcNow;
        _ = Task.Run(async () =>
        {
            try
            {
                var target = TranslationLanguage.Resolve("简体中文") ?? TranslationLanguage.SavedTarget;
                string reply;
                if (cfg.Provider == TranslationProviderKind.OpenAI)
                {
                    reply = await AiClient.CompleteAsync(
                        cfg.ToAiEndpoint(),
                        [AiMessage.User(AiMessagePart.FromText("Translate to Simplified Chinese only: Hello, world!"))],
                        ct, cfg.AllowHttp);
                }
                else
                {
                    reply = await TranslationClient.TranslateAsync("Hello, world!", null, target, cfg, ct);
                }
                var sec = (DateTime.UtcNow - started).TotalSeconds;
                var preview = reply.Trim();
                if (preview.Length > 40) preview = preview[..40];
                Program.RunOnUi(() =>
                {
                    if (Current != this) return;
                    PInvoke.EnableWindow(transTestButton, true);
                    ShowTransStatus($"测试成功（{sec:0.1} 秒），译文：{preview}");
                });
            }
            catch (Exception ex)
            {
                Program.RunOnUi(() =>
                {
                    if (Current != this) return;
                    PInvoke.EnableWindow(transTestButton, true);
                    ShowTransStatus(ex.Message);
                });
            }
        });
    }

    void ClearTranslation()
    {
        TranslationRouter.ClearDedicated();
        providerDrafts.Clear();
        bool prevInit = initializing;
        initializing = true;
        try
        {
            PInvoke.SendMessage(transEnableCheck, BmSetCheck, 0, 0);
            PInvoke.SetWindowText(transUrlEdit, "");
            PInvoke.SetWindowText(transKeyEdit, "");
            PInvoke.SetWindowText(transSecretEdit, "");
            PInvoke.SetWindowText(transRegionEdit, "");
            PInvoke.SetWindowText(transModelCombo, "");
            PInvoke.SendMessage(transAllowHttpCheck, BmSetCheck, 0, 0);
        }
        finally
        {
            initializing = prevInit;
        }
        TranslationPanelWindow.RefreshModelIfOpen();
        ShowTransStatus("已清空单独的翻译接口配置，当前将使用「AI 接口与整理」进行翻译。");
    }

    HWND AddLabel(string text, int x, int y, int w)
    {
        var label = Program.CreateRawWindow(
            (WINDOW_EX_STYLE)0,
            "STATIC",
            text,
            WINDOW_STYLE.WS_CHILD | WINDOW_STYLE.WS_VISIBLE,
            x, y, w, 20,
            Handle);
        ApplyFont(label);
        return label;
    }

    HWND AddEdit(int x, int y, int w, string value, bool password, bool multiline)
    {
        uint style = 0x0080u; // ES_AUTOHSCROLL
        if (password) style |= 0x0020u; // ES_PASSWORD
        if (multiline) style = 0x0004u | 0x0040u | 0x1000u; // ES_MULTILINE | ES_AUTOVSCROLL | ES_WANTRETURN
        var edit = Program.CreateRawWindow(
            WINDOW_EX_STYLE.WS_EX_CLIENTEDGE,
            "EDIT",
            value,
            WINDOW_STYLE.WS_CHILD | WINDOW_STYLE.WS_VISIBLE | WINDOW_STYLE.WS_TABSTOP | (WINDOW_STYLE)style,
            x, y, w, 24,
            Handle);
        ApplyFont(edit);
        return edit;
    }

    HWND AddCombo(int x, int y, int w, bool dropList, uint id)
    {
        uint cbStyle = dropList ? 0x0003u : 0x0002u; // CBS_DROPDOWNLIST : CBS_DROPDOWN
        var combo = Program.CreateControl(
            Handle,
            "COMBOBOX",
            "",
            WINDOW_STYLE.WS_CHILD | WINDOW_STYLE.WS_VISIBLE | WINDOW_STYLE.WS_TABSTOP | WINDOW_STYLE.WS_VSCROLL | (WINDOW_STYLE)(cbStyle | 0x0040u),
            x, y, w, 220,
            id);
        ApplyFont(combo);
        return combo;
    }

    unsafe void AddComboItem(HWND combo, string text)
    {
        fixed (char* p = text)
        {
            PInvoke.SendMessage(combo, CbAddString, 0, (nint)p);
        }
    }

    HWND AddButton(string title, int id, int x, int y, int w, int h)
    {
        var button = Program.CreateControl(
            Handle,
            "BUTTON",
            title,
            WINDOW_STYLE.WS_CHILD | WINDOW_STYLE.WS_VISIBLE | WINDOW_STYLE.WS_TABSTOP,
            x, y, w, h,
            (uint)id);
        ApplyFont(button);
        return button;
    }

    void ApplyFont(HWND hwnd)
    {
        if (fontHandle != 0) PInvoke.SendMessage(hwnd, WmSetFont, new WPARAM((nuint)fontHandle), 1);
    }

    AiEndpoint DraftEndpoint() => new()
    {
        BaseUrl = ReadText(endpointEdit),
        ApiKey = ReadText(keyEdit),
        Model = ReadText(modelCombo),
    };

    void ShowStatus(string message) => PInvoke.SetWindowText(statusLabel, message);

    void FetchModels()
    {
        var ep = DraftEndpoint();
        if (string.IsNullOrWhiteSpace(ep.BaseUrl)) { ShowStatus("先填接口地址"); return; }
        taskCts?.Cancel();
        taskCts = new CancellationTokenSource();
        var ct = taskCts.Token;
        PInvoke.EnableWindow(fetchButton, false);
        ShowStatus("正在获取模型列表…");
        bool allowHttp = PInvoke.SendMessage(allowHttpCheck, BmGetCheck, 0, 0).Value != 0;
        _ = Task.Run(async () =>
        {
            try
            {
                var models = await AiClient.ListModelsAsync(ep, ct, allowHttp);
                Program.RunOnUi(() =>
                {
                    if (Current != this) return;
                    PInvoke.EnableWindow(fetchButton, true);
                    var currentText = ReadText(modelCombo);
                    PInvoke.SendMessage(modelCombo, CbResetContent, 0, 0);
                    foreach (var m in models) AddComboItem(modelCombo, m);
                    if (!string.IsNullOrEmpty(currentText)) PInvoke.SetWindowText(modelCombo, currentText);
                    else if (models.Count > 0) PInvoke.SetWindowText(modelCombo, models[0]);
                    ShowStatus(models.Count == 0
                        ? "这个服务没有返回模型列表，请手动填写模型名"
                        : $"找到 {models.Count} 个模型，点模型框右侧箭头选择");
                });
            }
            catch (Exception ex)
            {
                Program.RunOnUi(() =>
                {
                    if (Current != this) return;
                    PInvoke.EnableWindow(fetchButton, true);
                    ShowStatus("获取模型失败：" + ex.Message);
                });
            }
        });
    }

    void TestConnection()
    {
        var ep = DraftEndpoint();
        if (string.IsNullOrWhiteSpace(ep.BaseUrl) || string.IsNullOrWhiteSpace(ep.Model))
        {
            ShowStatus("先填接口地址和模型名");
            return;
        }
        taskCts?.Cancel();
        taskCts = new CancellationTokenSource();
        var ct = taskCts.Token;
        PInvoke.EnableWindow(testButton, false);
        ShowStatus($"正在连接 {ep.ChatUrl} …");
        bool allowHttp = PInvoke.SendMessage(allowHttpCheck, BmGetCheck, 0, 0).Value != 0;
        var started = DateTime.UtcNow;
        _ = Task.Run(async () =>
        {
            try
            {
                var reply = "";
                await foreach (var delta in AiClient.StreamAsync(ep, [AiMessage.User(AiMessagePart.FromText("请只回复两个字：你好"))], ct, allowHttp))
                {
                    reply += delta;
                    if (reply.Length > 60) break;
                }
                var sec = (DateTime.UtcNow - started).TotalSeconds;
                var preview = reply.Trim();
                if (preview.Length > 40) preview = preview[..40];
                Program.RunOnUi(() =>
                {
                    if (Current != this) return;
                    PInvoke.EnableWindow(testButton, true);
                    ShowStatus($"连接成功，用时 {sec:0.1} 秒。模型回复：{preview}");
                });
            }
            catch (Exception ex)
            {
                Program.RunOnUi(() =>
                {
                    if (Current != this) return;
                    PInvoke.EnableWindow(testButton, true);
                    ShowStatus(ex.Message);
                });
            }
        });
    }

    public unsafe LRESULT HandleMessage(uint msg, WPARAM wParam, LPARAM lParam)
    {
        switch (msg)
        {
            case WmCtlColorStatic:
                PInvoke.SetBkMode(new HDC((nint)wParam.Value), BACKGROUND_MODE.TRANSPARENT);
                return new LRESULT((nint)bgBrush.Value);
            case WmCommand:
                int id = (int)(wParam.Value & 0xFFFF);
                int code = (int)((wParam.Value >> 16) & 0xFFFF);
                var ctrl = new HWND((nint)lParam.Value);
                if (!initializing &&
                    ((code == 0x0300 && (ctrl == transUrlEdit || ctrl == transKeyEdit || ctrl == transSecretEdit || ctrl == transRegionEdit)) ||
                     (code == 5 && ctrl == transModelCombo)))
                {
                    if (!string.IsNullOrWhiteSpace(ReadText(ctrl)))
                    {
                        PInvoke.SendMessage(transEnableCheck, BmSetCheck, 1, 0);
                    }
                    return default;
                }
                if (id == IdTransProvider && code == 1) // CBN_SELCHANGE
                {
                    providerDrafts[activeDraftProvider] = DraftTranslationConfig(activeDraftProvider);
                    var next = SelectedTranslationProvider();
                    activeDraftProvider = next;
                    var nextDraft = providerDrafts.TryGetValue(next, out var saved)
                        ? saved
                        : new TranslationConfig { Provider = next };
                    ApplyTranslationDraft(nextDraft);
                    UpdateTranslationProviderUi(resetHint: true);
                    return default;
                }
                if (id == IdTransPreset && code == 1)
                {
                    int idx = (int)PInvoke.SendMessage(transPresetCombo, CbGetCurSel, 0, 0).Value - 1;
                    if (idx >= 0 && idx < AiEndpoint.Presets.Length)
                    {
                        PInvoke.SetWindowText(transUrlEdit, AiEndpoint.Presets[idx].Url);
                        PInvoke.SendMessage(transEnableCheck, BmSetCheck, 1, 0);
                        ShowTransStatus($"已填入「{AiEndpoint.Presets[idx].Name}」地址，再填 Key 和模型名。");
                    }
                    return default;
                }
                if (id == IdPreset && code == 1) // CBN_SELCHANGE
                {
                    int idx = (int)PInvoke.SendMessage(presetCombo, CbGetCurSel, 0, 0).Value - 1;
                    if (idx >= 0 && idx < AiEndpoint.Presets.Length)
                    {
                        PInvoke.SetWindowText(endpointEdit, AiEndpoint.Presets[idx].Url);
                        ShowStatus($"已填入「{AiEndpoint.Presets[idx].Name}」地址，再填 Key 和模型名。");
                    }
                    return default;
                }
                if (code == 0)
                {
                    switch (id)
                    {
                        case IdTabTrans:
                            SwitchTab(0);
                            return default;
                        case IdTabAi:
                            SwitchTab(1);
                            return default;
                        case IdTransFetchModels:
                            FetchTranslationModels();
                            return default;
                        case IdTransTest:
                            TestTranslationConnection();
                            return default;
                        case IdTransClear:
                            ClearTranslation();
                            return default;
                        case IdFetchModels:
                            FetchModels();
                            return default;
                        case IdResetInstruction:
                            PInvoke.SetWindowText(instructionEdit, AppSettings.DefaultAiInstruction);
                            return default;
                        case IdTestConnection:
                            TestConnection();
                            return default;
                        case IdSave:
                            if (!SaveAll()) return default;
                            TranslationPanelWindow.RefreshModelIfOpen();
                            PInvoke.DestroyWindow(Handle);
                            return default;
                        case IdCancel:
                            PInvoke.DestroyWindow(Handle);
                            return default;
                    }
                }
                return default;
            case WmDestroy:
                taskCts?.Cancel();
                taskCts = null;
                if (Current == this) Current = null;
                if (!bgBrush.IsNull) PInvoke.DeleteObject(bgBrush);
                font?.Dispose();
                font = null;
                return default;
        }
        return PInvoke.DefWindowProc(Handle, msg, wParam, lParam);
    }

    bool SaveAll()
    {
        var tCfg = DraftTranslationConfig();
        bool tEnabled = PInvoke.SendMessage(transEnableCheck, BmGetCheck, 0, 0).Value != 0;
        if (tEnabled && !tCfg.IsConfigured)
        {
            SwitchTab(0);
            ShowTransStatus("当前翻译接口必填项尚未填完整；若暂不启用，请取消勾选「启用单独的翻译接口」");
            return false;
        }

        Program.Settings.TranslationApiEnabled = tEnabled;
        Program.Settings.TranslationApiProvider = tCfg.Provider.StorageKey();
        Program.Settings.TranslationApiEndpoint = tCfg.BaseUrl;
        Program.Settings.TranslationApiKey = tCfg.ApiKey;
        Program.Settings.TranslationApiSecret = tCfg.SecretOrRegion;
        Program.Settings.TranslationApiModel = tCfg.Model;
        Program.Settings.TranslationApiAllowHttp = tCfg.AllowHttp;

        Program.Settings.AiEndpoint = ReadText(endpointEdit);
        Program.Settings.AiKey = ReadText(keyEdit);
        Program.Settings.AiModel = ReadText(modelCombo);
        Program.Settings.AiSendImages = PInvoke.SendMessage(imageModeCombo, CbGetCurSel, 0, 0).Value == 0;
        Program.Settings.AiAllowHttp = PInvoke.SendMessage(allowHttpCheck, BmGetCheck, 0, 0).Value != 0;
        var instr = ReadText(instructionEdit);
        Program.Settings.AiInstruction = string.IsNullOrWhiteSpace(instr) ? AppSettings.DefaultAiInstruction : instr;

        Program.SaveSettings();
        return true;
    }

    static string ReadText(HWND hwnd)
    {
        int len = PInvoke.GetWindowTextLength(hwnd);
        if (len <= 0) return "";
        var buffer = new char[len + 1];
        int read = PInvoke.GetWindowText(hwnd, buffer);
        return new string(buffer, 0, Math.Clamp(read, 0, len)).Trim();
    }
}

/// <summary>快捷键设置窗口：支持自定义全部全局快捷键与恢复默认。</summary>
sealed class HotkeySettingsWindow
{
    const uint WmDestroy = 0x0002;
    const uint WmKeyDown = 0x0100;
    const uint WmSysKeyDown = 0x0104;
    const uint WmCommand = 0x0111;
    const uint WmCtlColorStatic = 0x0138;
    const uint WmSetFont = 0x0030;

    const int VkEscape = 0x1B;
    const int VkBack = 0x08;
    const int VkDelete = 0x2E;
    const int VkControl = 0x11;
    const int VkShift = 0x10;
    const int VkMenu = 0x12;
    const int VkLWin = 0x5B;
    const int VkRWin = 0x5C;

    const int IdReset = 200;
    const int IdDone = 201;

    public HWND Handle { get; }
    public static HotkeySettingsWindow? Current;

    readonly Dictionary<HotkeyAction, HWND> buttons = [];
    readonly HWND statusLabel;
    HotkeyAction? recording;
    IDisposable? font;
    nint fontHandle;
    HBRUSH bgBrush;

    HotkeySettingsWindow()
    {
        int screenW = Math.Max(800, PInvoke.GetSystemMetrics(SYSTEM_METRICS_INDEX.SM_CXSCREEN));
        int screenH = Math.Max(600, PInvoke.GetSystemMetrics(SYSTEM_METRICS_INDEX.SM_CYSCREEN));
        int width = 460;
        int height = Math.Max(520, 58 + HotkeyManager.AllActions.Length * 34 + 104);
        int x = (screenW - width) / 2;
        int y = (screenH - height) / 2;

        Handle = Program.CreateRawWindow(
            WINDOW_EX_STYLE.WS_EX_TOPMOST,
            "TietuWindow",
            "快捷键设置",
            WINDOW_STYLE.WS_POPUP | WINDOW_STYLE.WS_CAPTION | WINDOW_STYLE.WS_SYSMENU,
            x, y, width, height,
            HWND.Null);
        Current = this;
        WinWindowStyling.ApplyModernFrame(Handle);
        bgBrush = PInvoke.CreateSolidBrush(new COLORREF(0x00F5F5F5));

        try
        {
            var f = PInvoke.CreateFont(-14, 0, 0, 0, 400, 0, 0, 0, 1, 0, 0, 0, 0, "Microsoft YaHei UI");
            font = f;
            fontHandle = f.DangerousGetHandle();
        }
        catch
        {
        }

        var intro = Program.CreateRawWindow(
            (WINDOW_EX_STYLE)0,
            "STATIC",
            "点右侧按钮，再按下新组合键（Ctrl/Alt/Shift + 按键，或单独 F1–F12）。Delete 清除，Esc 取消。",
            WINDOW_STYLE.WS_CHILD | WINDOW_STYLE.WS_VISIBLE,
            18, 14, width - 36, 36,
            Handle);
        ApplyFont(intro);

        int yPos = 58;
        foreach (var action in HotkeyManager.AllActions)
        {
            var label = Program.CreateRawWindow(
                (WINDOW_EX_STYLE)0,
                "STATIC",
                HotkeyManager.TitleOf(action),
                WINDOW_STYLE.WS_CHILD | WINDOW_STYLE.WS_VISIBLE,
                18, yPos + 4, 240, 22,
                Handle);
            ApplyFont(label);

            var btn = Program.CreateControl(
                Handle,
                "BUTTON",
                HotkeyManager.DisplayOf(action),
                WINDOW_STYLE.WS_CHILD | WINDOW_STYLE.WS_VISIBLE | WINDOW_STYLE.WS_TABSTOP,
                width - 178, yPos, 160, 28,
                (uint)(1000 + (int)action));
            ApplyFont(btn);
            buttons[action] = btn;
            yPos += 34;
        }

        statusLabel = Program.CreateRawWindow(
            (WINDOW_EX_STYLE)0,
            "STATIC",
            "修改后会马上生效。",
            WINDOW_STYLE.WS_CHILD | WINDOW_STYLE.WS_VISIBLE,
            18, height - 80, width - 210, 24,
            Handle);
        ApplyFont(statusLabel);

        var resetBtn = Program.CreateControl(Handle, "BUTTON", "恢复默认", WINDOW_STYLE.WS_CHILD | WINDOW_STYLE.WS_VISIBLE, width - 190, height - 84, 84, 28, IdReset);
        var doneBtn = Program.CreateControl(Handle, "BUTTON", "完成", WINDOW_STYLE.WS_CHILD | WINDOW_STYLE.WS_VISIBLE, width - 98, height - 84, 80, 28, IdDone);
        ApplyFont(resetBtn);
        ApplyFont(doneBtn);

        PInvoke.ShowWindow(Handle, SHOW_WINDOW_CMD.SW_SHOW);
        PInvoke.SetForegroundWindow(Handle);
    }

    public static void Open()
    {
        if (Current != null)
        {
            PInvoke.ShowWindow(Current.Handle, SHOW_WINDOW_CMD.SW_SHOW);
            PInvoke.SetForegroundWindow(Current.Handle);
            return;
        }
        new HotkeySettingsWindow();
    }

    void ApplyFont(HWND hwnd)
    {
        if (fontHandle != 0) PInvoke.SendMessage(hwnd, WmSetFont, new WPARAM((nuint)fontHandle), 1);
    }

    void RefreshButtons()
    {
        foreach (var (action, btn) in buttons)
        {
            if (recording == action)
                PInvoke.SetWindowText(btn, "请按键…");
            else
                PInvoke.SetWindowText(btn, HotkeyManager.DisplayOf(action));
        }
    }

    public bool HandleDialogKey(uint msg, uint vk)
    {
        if (recording is not HotkeyAction action) return false;
        if (msg != WmKeyDown && msg != WmSysKeyDown) return false;
        if (vk is VkControl or VkShift or VkMenu or VkLWin or VkRWin) return true;

        if (vk == VkEscape)
        {
            recording = null;
            HotkeyManager.Resume();
            PInvoke.SetWindowText(statusLabel, "已取消");
            RefreshButtons();
            return true;
        }
        if (vk is VkBack or VkDelete)
        {
            var (_, msgText) = HotkeyManager.SetBinding(action, null);
            recording = null;
            PInvoke.SetWindowText(statusLabel, msgText);
            RefreshButtons();
            return true;
        }

        uint mod = 0;
        if ((PInvoke.GetKeyState(VkControl) & 0x8000) != 0) mod |= 0x0002;
        if ((PInvoke.GetKeyState(VkMenu) & 0x8000) != 0) mod |= 0x0001;
        if ((PInvoke.GetKeyState(VkShift) & 0x8000) != 0) mod |= 0x0004;
        if (((PInvoke.GetKeyState(VkLWin) & 0x8000) != 0) || ((PInvoke.GetKeyState(VkRWin) & 0x8000) != 0)) mod |= 0x0008;

        var (ok, status) = HotkeyManager.SetBinding(action, new HotkeyBinding { Enabled = true, Modifiers = mod, Vk = vk });
        PInvoke.SetWindowText(statusLabel, status);
        if (ok)
        {
            recording = null;
            RefreshButtons();
        }
        return true;
    }

    public unsafe LRESULT HandleMessage(uint msg, WPARAM wParam, LPARAM lParam)
    {
        switch (msg)
        {
            case WmCtlColorStatic:
                PInvoke.SetBkMode(new HDC((nint)wParam.Value), BACKGROUND_MODE.TRANSPARENT);
                return new LRESULT((nint)bgBrush.Value);
            case WmCommand:
                int id = (int)(wParam.Value & 0xFFFF);
                int code = (int)((wParam.Value >> 16) & 0xFFFF);
                if (code == 0)
                {
                    if (id == IdReset)
                    {
                        recording = null;
                        HotkeyManager.ResetDefaults();
                        PInvoke.SetWindowText(statusLabel, "已恢复默认快捷键");
                        RefreshButtons();
                        return default;
                    }
                    if (id == IdDone)
                    {
                        PInvoke.DestroyWindow(Handle);
                        return default;
                    }
                    if (id >= 1000 && Enum.IsDefined(typeof(HotkeyAction), id - 1000))
                    {
                        recording = (HotkeyAction)(id - 1000);
                        HotkeyManager.Suspend();
                        PInvoke.SetWindowText(statusLabel, $"正在设置「{HotkeyManager.TitleOf(recording.Value)}」");
                        RefreshButtons();
                        PInvoke.SetFocus(Handle);
                        return default;
                    }
                }
                return default;
            case WmDestroy:
                if (recording != null)
                {
                    recording = null;
                    HotkeyManager.Resume();
                }
                if (Current == this) Current = null;
                if (!bgBrush.IsNull) PInvoke.DeleteObject(bgBrush);
                font?.Dispose();
                font = null;
                return default;
        }
        return PInvoke.DefWindowProc(Handle, msg, wParam, lParam);
    }
}

static class WinWindowStyling
{
    public static unsafe void ApplyModernFrame(HWND hwnd)
    {
        // Windows 11 rounded corners (DWMWA_WINDOW_CORNER_PREFERENCE = 33, DWMWCP_ROUND = 2)
        int round = 2;
        PInvoke.DwmSetWindowAttribute(hwnd, (DWMWINDOWATTRIBUTE)33, &round, sizeof(int));
        // Windows 11 Acrylic/Mica backdrop (DWMWA_SYSTEMBACKDROP_TYPE = 38, DWMSBT_TRANSIENTWINDOW = 3 / Acrylic)
        int backdrop = 3;
        PInvoke.DwmSetWindowAttribute(hwnd, (DWMWINDOWATTRIBUTE)38, &backdrop, sizeof(int));
    }
}
