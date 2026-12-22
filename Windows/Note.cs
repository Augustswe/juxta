using System.Drawing;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using Windows.Win32;
using Windows.Win32.Foundation;
using Windows.Win32.UI.WindowsAndMessaging;

namespace Tietu;

/// <summary>简化版速记窗口：多行文字自动保存在「文稿/浮图/速记/速记.md」，支持 AI 整理。</summary>
sealed class NoteWindow
{
    const uint WmDestroy = 0x0002;
    const uint WmSize = 0x0005;
    const uint WmSetFocus = 0x0007;
    const uint WmClose = 0x0010;
    const uint WmSetFont = 0x0030;

    public HWND Handle { get; }
    public static NoteWindow? Current;
    public static string LastBeforeAi = "";

    HWND edit;
    IDisposable? font;

    NoteWindow()
    {
        Handle = Program.CreateRawWindow(
            WINDOW_EX_STYLE.WS_EX_TOPMOST | WINDOW_EX_STYLE.WS_EX_TOOLWINDOW,
            "TietuWindow",
            "速记",
            WINDOW_STYLE.WS_OVERLAPPEDWINDOW,
            160, 120, 560, 440,
            HWND.Null);
        Current = this;
        edit = Program.CreateRawWindow(
            (WINDOW_EX_STYLE)0,
            "EDIT",
            "",
            WINDOW_STYLE.WS_CHILD | WINDOW_STYLE.WS_VISIBLE | WINDOW_STYLE.WS_VSCROLL
                | (WINDOW_STYLE)(0x0004u | 0x0040u | 0x1000u | 0x0100u),
            0, 0, 560, 440,
            Handle);
        try
        {
            var f = PInvoke.CreateFont(-18, 0, 0, 0, 400, 0, 0, 0, 1, 0, 0, 0, 0, "Microsoft YaHei UI");
            font = f;
            PInvoke.SendMessage(edit, WmSetFont, new WPARAM((nuint)(nint)f.DangerousGetHandle()), 1);
        }
        catch
        {
        }
        var saved = LoadSaved();
        if (!string.IsNullOrEmpty(saved))
        {
            PInvoke.SetWindowText(edit, saved);
        }
        ResizeEdit();
        PInvoke.ShowWindow(Handle, SHOW_WINDOW_CMD.SW_SHOW);
        PInvoke.SetForegroundWindow(Handle);
        PInvoke.SetFocus(edit);
    }

    public static void Toggle()
    {
        if (Current == null)
        {
            new NoteWindow();
            return;
        }
        if (PInvoke.IsWindowVisible(Current.Handle))
        {
            SaveNow();
            PInvoke.ShowWindow(Current.Handle, SHOW_WINDOW_CMD.SW_HIDE);
        }
        else
        {
            PInvoke.ShowWindow(Current.Handle, SHOW_WINDOW_CMD.SW_SHOW);
            PInvoke.SetForegroundWindow(Current.Handle);
            PInvoke.SetFocus(Current.edit);
        }
    }

    public static void ShowNote()
    {
        if (Current == null)
        {
            new NoteWindow();
            return;
        }
        PInvoke.ShowWindow(Current.Handle, SHOW_WINDOW_CMD.SW_SHOW);
        PInvoke.SetForegroundWindow(Current.Handle);
        PInvoke.SetFocus(Current.edit);
    }

    static string NoteFolder()
    {
        var docs = Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments);
        var folder = Path.Combine(docs, Program.AppName, "速记");
        Directory.CreateDirectory(folder);
        return folder;
    }

    static string NotePath() => Path.Combine(NoteFolder(), "速记.md");

    static string LoadSaved()
    {
        try
        {
            var path = NotePath();
            return File.Exists(path) ? File.ReadAllText(path) : "";
        }
        catch
        {
            return "";
        }
    }

    public static void SaveNow()
    {
        if (Current == null || Current.edit.IsNull) return;
        try
        {
            File.WriteAllText(NotePath(), GetText());
        }
        catch
        {
        }
    }

    public static string GetText()
    {
        if (Current == null || Current.edit.IsNull) return "";
        int len = PInvoke.GetWindowTextLength(Current.edit);
        if (len <= 0) return "";
        var buffer = new char[len + 1];
        int read = PInvoke.GetWindowText(Current.edit, buffer);
        return new string(buffer, 0, Math.Clamp(read, 0, len));
    }

    public static void SetText(string text)
    {
        if (Current == null || Current.edit.IsNull) return;
        PInvoke.SetWindowText(Current.edit, text);
    }

    public static void ReplaceWithAi(string content)
    {
        ShowNote();
        SetText(content);
        SaveNow();
    }

    public static void RestoreBeforeAi()
    {
        if (Current == null || string.IsNullOrEmpty(LastBeforeAi))
        {
            PInvoke.MessageBox(Program.MessageWindow, "没有可以恢复的内容。", "速记", MESSAGEBOX_STYLE.MB_OK | MESSAGEBOX_STYLE.MB_ICONINFORMATION);
            return;
        }
        ShowNote();
        SetText(LastBeforeAi);
        LastBeforeAi = "";
        SaveNow();
    }

    void ResizeEdit()
    {
        if (edit.IsNull) return;
        PInvoke.GetClientRect(Handle, out var rect);
        PInvoke.MoveWindow(edit, 0, 0, Math.Max(1, rect.right - rect.left), Math.Max(1, rect.bottom - rect.top), true);
    }

    public LRESULT HandleMessage(uint msg, WPARAM wParam, LPARAM lParam)
    {
        switch (msg)
        {
            case WmSize:
                ResizeEdit();
                return default;
            case WmSetFocus:
                if (!edit.IsNull) PInvoke.SetFocus(edit);
                return default;
            case WmClose:
                SaveNow();
                PInvoke.ShowWindow(Handle, SHOW_WINDOW_CMD.SW_HIDE);
                return default;
            case WmDestroy:
                SaveNow();
                if (Current == this) Current = null;
                font?.Dispose();
                font = null;
                return default;
        }
        return PInvoke.DefWindowProc(Handle, msg, wParam, lParam);
    }
}

/// <summary>AI 整理设置窗口：接口地址、API Key、模型。</summary>
sealed class AiSettingsWindow
{
    const uint WmDestroy = 0x0002;
    const uint WmCommand = 0x0111;
    const uint WmSetFont = 0x0030;

    public HWND Handle { get; }
    public static AiSettingsWindow? Current;

    readonly HWND endpointEdit;
    readonly HWND keyEdit;
    readonly HWND modelEdit;
    IDisposable? font;
    nint fontHandle;

    AiSettingsWindow()
    {
        int screenW = Math.Max(800, PInvoke.GetSystemMetrics(SYSTEM_METRICS_INDEX.SM_CXSCREEN));
        int screenH = Math.Max(600, PInvoke.GetSystemMetrics(SYSTEM_METRICS_INDEX.SM_CYSCREEN));
        int width = 520;
        int height = 280;
        int x = (screenW - width) / 2;
        int y = (screenH - height) / 2;
        Handle = Program.CreateRawWindow(
            WINDOW_EX_STYLE.WS_EX_TOOLWINDOW,
            "TietuWindow",
            "AI 整理设置",
            WINDOW_STYLE.WS_POPUP | WINDOW_STYLE.WS_CAPTION | WINDOW_STYLE.WS_SYSMENU,
            x, y, width, height,
            HWND.Null);
        Current = this;

        var settings = Program.Settings;
        try
        {
            var f = PInvoke.CreateFont(-15, 0, 0, 0, 400, 0, 0, 0, 1, 0, 0, 0, 0, "Microsoft YaHei UI");
            font = f;
            fontHandle = f.DangerousGetHandle();
            PInvoke.SendMessage(Handle, WmSetFont, new WPARAM((nuint)(nint)fontHandle), 1);
        }
        catch
        {
        }

        AddLabel("接口地址（兼容 OpenAI /chat/completions）", 16, 14);
        endpointEdit = AddEdit(16, 36, width - 32, settings.AiEndpoint, password: false);
        AddLabel("API Key", 16, 72);
        keyEdit = AddEdit(16, 94, width - 32, settings.AiKey, password: true);
        AddLabel("模型", 16, 130);
        modelEdit = AddEdit(16, 152, width - 32, settings.AiModel, password: false);
        AddButton("保存", 1, width - 210, 206, 90, 30);
        AddButton("取消", 2, width - 110, 206, 90, 30);

        PInvoke.ShowWindow(Handle, SHOW_WINDOW_CMD.SW_SHOW);
        PInvoke.SetForegroundWindow(Handle);
        PInvoke.SetFocus(endpointEdit);
    }

    public static void Open()
    {
        if (Current != null)
        {
            PInvoke.SetForegroundWindow(Current.Handle);
            PInvoke.SetFocus(Current.endpointEdit);
            return;
        }
        new AiSettingsWindow();
    }

    void AddLabel(string text, int x, int y)
    {
        var label = Program.CreateRawWindow(
            (WINDOW_EX_STYLE)0,
            "STATIC",
            text,
            WINDOW_STYLE.WS_CHILD | WINDOW_STYLE.WS_VISIBLE,
            x, y, 460, 20,
            Handle);
        ApplyFont(label);
    }

    HWND AddEdit(int x, int y, int w, string value, bool password)
    {
        uint extra = password ? 0x0020u : 0x0080u;
        var edit = Program.CreateRawWindow(
            WINDOW_EX_STYLE.WS_EX_CLIENTEDGE,
            "EDIT",
            value,
            WINDOW_STYLE.WS_CHILD | WINDOW_STYLE.WS_VISIBLE | WINDOW_STYLE.WS_TABSTOP | (WINDOW_STYLE)extra,
            x, y, w, 24,
            Handle);
        ApplyFont(edit);
        return edit;
    }

    void AddButton(string title, int id, int x, int y, int w, int h)
    {
        var button = Program.CreateControl(
            Handle,
            "BUTTON",
            title,
            WINDOW_STYLE.WS_CHILD | WINDOW_STYLE.WS_VISIBLE | WINDOW_STYLE.WS_TABSTOP,
            x, y, w, h,
            (uint)id);
        ApplyFont(button);
    }

    void ApplyFont(HWND hwnd)
    {
        if (fontHandle != 0)
        {
            PInvoke.SendMessage(hwnd, WmSetFont, new WPARAM((nuint)fontHandle), 1);
        }
    }

    public LRESULT HandleMessage(uint msg, WPARAM wParam, LPARAM lParam)
    {
        switch (msg)
        {
            case WmCommand:
                int id = (int)(wParam.Value & 0xFFFF);
                int code = (int)((wParam.Value >> 16) & 0xFFFF);
                if (code == 0 && id == 1)
                {
                    Program.UpdateAiSettings(
                        ReadText(endpointEdit),
                        ReadText(keyEdit),
                        ReadText(modelEdit));
                    PInvoke.DestroyWindow(Handle);
                }
                else if (code == 0 && id == 2)
                {
                    PInvoke.DestroyWindow(Handle);
                }
                return default;
            case WmDestroy:
                if (Current == this) Current = null;
                font?.Dispose();
                font = null;
                return default;
        }
        return PInvoke.DefWindowProc(Handle, msg, wParam, lParam);
    }

    static string ReadText(HWND edit)
    {
        int len = PInvoke.GetWindowTextLength(edit);
        if (len <= 0) return "";
        var buffer = new char[len + 1];
        int read = PInvoke.GetWindowText(edit, buffer);
        return new string(buffer, 0, Math.Clamp(read, 0, len)).Trim();
    }
}
