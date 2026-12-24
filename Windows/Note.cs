using System.IO;
using Windows.Win32;
using Windows.Win32.Foundation;
using Windows.Win32.UI.WindowsAndMessaging;

namespace Tietu;

/// <summary>速记窗口：多行文字自动保存在「文稿/浮图/速记/速记.md」，支持 AI 整理、复制即记与划词追加。</summary>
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
        WinWindowStyling.ApplyModernFrame(Handle);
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
            PInvoke.SetWindowText(edit, saved.Replace("\r\n", "\n").Replace("\n", "\r\n"));
        }
        ResizeEdit();
        PInvoke.ShowWindow(Handle, SHOW_WINDOW_CMD.SW_SHOW);
        PInvoke.SetForegroundWindow(Handle);
        PInvoke.SetFocus(edit);
    }

    public static bool IsVisible => Current != null && PInvoke.IsWindowVisible(Current.Handle);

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
            File.WriteAllText(NotePath(), GetText().Replace("\r\n", "\n"));
        }
        catch
        {
        }
    }

    public static string GetText()
    {
        if (Current != null && !Current.edit.IsNull)
        {
            int len = PInvoke.GetWindowTextLength(Current.edit);
            if (len <= 0) return "";
            var buffer = new char[len + 1];
            int read = PInvoke.GetWindowText(Current.edit, buffer);
            return new string(buffer, 0, Math.Clamp(read, 0, len));
        }
        return LoadSaved();
    }

    public static void SetText(string text)
    {
        var normalized = (text ?? "").Replace("\r\n", "\n").Replace("\n", "\r\n");
        if (Current != null && !Current.edit.IsNull)
        {
            PInvoke.SetWindowText(Current.edit, normalized);
        }
        try
        {
            File.WriteAllText(NotePath(), (text ?? "").Replace("\r\n", "\n"));
        }
        catch
        {
        }
    }

    public static void AppendLine(string snippet)
    {
        var clean = (snippet ?? "").Trim();
        if (clean.Length == 0) return;
        var existing = GetText().Replace("\r\n", "\n").TrimEnd();
        var next = string.IsNullOrEmpty(existing) ? clean : existing + "\n\n" + clean;
        SetText(next);
        if (IsVisible && Current != null && !Current.edit.IsNull)
        {
            int len = PInvoke.GetWindowTextLength(Current.edit);
            PInvoke.SendMessage(Current.edit, 0x00B1, new WPARAM((nuint)len), new LPARAM(len)); // EM_SETSEL
            PInvoke.SendMessage(Current.edit, 0x00B7, 0, 0); // EM_SCROLLCARET
        }
    }

    public static void ReplaceWithAi(string content)
    {
        ShowNote();
        SetText(content);
        SaveNow();
    }

    public static void RestoreBeforeAi()
    {
        if (string.IsNullOrEmpty(LastBeforeAi))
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
