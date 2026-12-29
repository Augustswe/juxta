using System.Collections.Concurrent;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using Microsoft.Win32;
using Windows.Win32;
using Windows.Win32.Foundation;
using Windows.Win32.Graphics.Gdi;
using Windows.Win32.System.Memory;
using Windows.Win32.UI.Controls.Dialogs;
using Windows.Win32.UI.Input.KeyboardAndMouse;
using Windows.Win32.UI.Shell;
using Windows.Win32.UI.WindowsAndMessaging;

namespace Tietu;

sealed class CaptureItem
{
    public Bitmap Image;
    public string Title;
    public DateTime Date;

    public CaptureItem(Bitmap image, string title)
    {
        Image = CloneBitmap(image);
        Title = title;
        Date = DateTime.Now;
    }

    public static Bitmap CloneBitmap(Bitmap bitmap)
    {
        return bitmap.Clone(new Rectangle(0, 0, bitmap.Width, bitmap.Height), PixelFormat.Format32bppArgb);
    }
}

sealed class AppSettings
{
    public const string DefaultAiInstruction = "请把下面的速记整理成结构清晰的中文 Markdown 笔记，保留关键信息。";

    public bool AutoPinClipboard { get; set; }
    public bool AutoPinScreenshots { get; set; }
    public bool AutoCollectNote { get; set; }
    public bool DidShowWelcome { get; set; }
    public float EditorLineWidth { get; set; } = 4.5f;
    public bool EditorFillEnabled { get; set; } = true;
    public string AiEndpoint { get; set; } = "";
    public string AiKey { get; set; } = "";
    public string AiModel { get; set; } = "";
    public bool AiAllowHttp { get; set; }
    public bool AiSendImages { get; set; } = true;
    public string AiInstruction { get; set; } = DefaultAiInstruction;
    public bool TranslationApiEnabled { get; set; }
    public string TranslationApiProvider { get; set; } = "deepl";
    public string TranslationApiEndpoint { get; set; } = "";
    public string TranslationApiKey { get; set; } = "";
    public string TranslationApiSecret { get; set; } = "";
    public string TranslationApiModel { get; set; } = "";
    public bool TranslationApiAllowHttp { get; set; }
    public string TranslationSourceTitle { get; set; } = TranslationLanguage.AutoTitle;
    public string TranslationTargetTitle { get; set; } = "简体中文";
    public string TranslationPanelFormat { get; set; } = "auto";
    public bool TranslationAutoTranslateOnPaste { get; set; }
    public bool TranslationPanelPinned { get; set; } = true;
    public int[]? TranslationPanelRect { get; set; }
    public float SpeechRate { get; set; } = 1.0f;
    public string SpeechEnglishAccent { get; set; } = "en-US";
    public string LastUpdateNotifiedVersion { get; set; } = "";
    public Dictionary<int, HotkeyBinding> Hotkeys { get; set; } = [];
}

static class Program
{
    public const string AppName = "浮图";
    public const string AppVersion = "1.3.8";

    const uint WmHotkey = 0x0312;
    const uint WmClipboard = 0x031D;
    const uint WmUser = 0x0400;
    const uint TrayMessage = WmUser + 1;
    const uint WmInvoke = WmUser + 2;
    const uint WmTimer = 0x0113;
    const uint WmDestroy = 0x0002;
    const uint WmRButtonUp = 0x0205;
    const int CfDib = 8;
    const int CfUnicodeText = 13;

    static readonly WNDPROC WindowProc = OnMessage;
    static HWND messageWindow;
    static Mutex? singleInstanceMutex;
    static readonly List<CaptureItem> history = new();
    static readonly List<PinWindow> pins = new();
    static readonly ConcurrentQueue<Action> uiActions = new();
    static readonly AppSettings settings = LoadSettings();
    public static AppSettings Settings => settings;
    static bool hidden;
    static bool passThrough;
    static float opacity = 1f;
    static uint clipboardSequence;
    static uint suppressClipboardSequence;
    static Recorder? recorder;
    static HICON trayIcon;
    static HICON trayIconBadge;
    static FileSystemWatcher? screenshotWatcher;

    public static HWND MessageWindow => messageWindow;
    public static ScreenshotEditor? Editor;
    public static ScreenshotPicker? Picker;
    public static List<PinWindow> Pins => pins;

    [STAThread]
    static void Main()
    {
        if (!AcquireSingleInstance()) return;
        MigrateLegacyData();
        var instance = PInvoke.GetModuleHandle((PCWSTR)null);
        unsafe
        {
            fixed (char* name = "TietuWindow")
            {
                var wc = new WNDCLASSEXW
                {
                    cbSize = (uint)Marshal.SizeOf<WNDCLASSEXW>(),
                    lpfnWndProc = WindowProc,
                    hInstance = instance,
                    lpszClassName = name,
                    hCursor = PInvoke.LoadCursor(default, (char*)32512),
                };
                PInvoke.RegisterClassEx(wc);
            }
        }

        messageWindow = CreateRawWindow(
            WINDOW_EX_STYLE.WS_EX_TOOLWINDOW,
            "TietuWindow",
            AppName,
            WINDOW_STYLE.WS_POPUP,
            0, 0, 0, 0,
            HWND.Null);
        PInvoke.AddClipboardFormatListener(messageWindow);
        HotkeyManager.RegisterAll();
        AddTrayIcon();
        RememberClipboard();
        StartScreenshotWatcher();
        if (!Environment.GetCommandLineArgs().Contains("--no-welcome") && !settings.DidShowWelcome)
        {
            settings.DidShowWelcome = true;
            SaveSettings();
            ShowHelp();
        }
        _ = Task.Run(async () =>
        {
            await Task.Delay(3000);
            UpdateChecker.CheckOnLaunch();
            while (true)
            {
                await Task.Delay(TimeSpan.FromHours(6));
                UpdateChecker.CheckOnLaunch();
            }
        });

        while (PInvoke.GetMessage(out var msg, HWND.Null, 0, 0))
        {
            if (HotkeySettingsWindow.Current != null &&
                HotkeySettingsWindow.Current.HandleDialogKey(msg.message, (uint)msg.wParam.Value))
            {
                continue;
            }
            PInvoke.TranslateMessage(msg);
            PInvoke.DispatchMessage(msg);
        }
    }

    static bool AcquireSingleInstance()
    {
        bool isRelaunch = Environment.GetCommandLineArgs().Contains("--relaunch");
        var deadline = DateTime.UtcNow.AddSeconds(isRelaunch ? 3 : 0);
        while (true)
        {
            var mutex = new Mutex(initiallyOwned: true, @"Local\TietuSingleInstance", out bool created);
            if (created)
            {
                singleInstanceMutex = mutex;
                return true;
            }
            mutex.Dispose();
            if (DateTime.UtcNow < deadline)
            {
                Thread.Sleep(50);
                continue;
            }
            return false;
        }
    }

    static unsafe LRESULT OnMessage(HWND hwnd, uint msg, WPARAM wParam, LPARAM lParam)
    {
        if (hwnd == messageWindow || hwnd == HWND.Null)
        {
            if (msg == WmHotkey) OnHotkey((int)wParam.Value);
            else if (msg == WmClipboard) RememberClipboard();
            else if (msg == WmInvoke) DrainUiActions();
            else if (msg == TrayMessage && lParam.Value == WmRButtonUp) ShowTrayMenu();
            else if (msg == WmTimer && recorder != null) recorder.Tick();
            else if (msg == WmDestroy)
            {
                screenshotWatcher?.Dispose();
                HotkeyManager.UnregisterAll();
                PInvoke.PostQuitMessage(0);
            }
        }

        var pin = pins.FirstOrDefault(p => p.Handle == hwnd);
        if (pin != null) return pin.HandleMessage(msg, wParam, lParam);
        if (Editor != null && Editor.Handle == hwnd) return Editor.HandleMessage(msg, wParam, lParam);
        if (Picker != null && Picker.Handle == hwnd) return Picker.HandleMessage(msg, wParam, lParam);
        if (NoteWindow.Current != null && NoteWindow.Current.Handle == hwnd) return NoteWindow.Current.HandleMessage(msg, wParam, lParam);
        if (AiSettingsWindow.Current != null && AiSettingsWindow.Current.Handle == hwnd) return AiSettingsWindow.Current.HandleMessage(msg, wParam, lParam);
        if (HotkeySettingsWindow.Current != null && HotkeySettingsWindow.Current.Handle == hwnd) return HotkeySettingsWindow.Current.HandleMessage(msg, wParam, lParam);
        if (TranslationPanelWindow.Current != null && TranslationPanelWindow.Current.Handle == hwnd) return TranslationPanelWindow.Current.HandleMessage(msg, wParam, lParam);
        if (OcrSidePanelWindow.Current != null && OcrSidePanelWindow.Current.Handle == hwnd) return OcrSidePanelWindow.Current.HandleMessage(msg, wParam, lParam);
        return PInvoke.DefWindowProc(hwnd, msg, wParam, lParam);
    }

    static void OnHotkey(int id)
    {
        switch ((HotkeyAction)id)
        {
            case HotkeyAction.Pin:
                if (CaretIsVisible()) PasteLatest();
                else PinLatest();
                break;
            case HotkeyAction.Capture:
                StartScreenshotPicker(includeSubRegions: false);
                break;
            case HotkeyAction.CaptureBlock:
                StartScreenshotPicker(includeSubRegions: true);
                break;
            case HotkeyAction.CaptureScreen:
                CaptureFullScreen();
                break;
            case HotkeyAction.Record:
                if (recorder != null) StopRecording();
                else StartRecordPicker();
                break;
            case HotkeyAction.PassThrough:
                passThrough = !passThrough;
                foreach (var pin in pins) pin.SetPassThrough(passThrough);
                break;
            case HotkeyAction.OpacityDown:
                SetOpacity(opacity - 0.1f);
                break;
            case HotkeyAction.OpacityUp:
                SetOpacity(opacity + 0.1f);
                break;
            case HotkeyAction.ToggleHidden:
                hidden = !hidden;
                foreach (var pin in pins) pin.SetHidden(hidden);
                break;
            case HotkeyAction.QuickNote:
                NoteWindow.Toggle();
                break;
            case HotkeyAction.CollectToNote:
                CollectSelectionToNote();
                break;
            case HotkeyAction.TranslatePanel:
                TranslationPanelWindow.Toggle();
                break;
        }
    }

    static void SetOpacity(float value)
    {
        opacity = Math.Clamp(value, 0.12f, 1f);
        foreach (var pin in pins) pin.SetOpacity(opacity);
    }

    static void PinLatest()
    {
        RememberClipboard();
        if (history.Count == 0) return;
        if (hidden)
        {
            hidden = false;
            foreach (var pin in pins) pin.SetHidden(false);
        }
        PinItem(history[0]);
    }

    static void PasteLatest()
    {
        RememberClipboard();
        if (history.Count == 0) return;
        PutImageOnClipboard(history[0].Image, suppressListener: true);
        SendCtrlKey('V');
    }

    static void CollectSelectionToNote()
    {
        uint before = PInvoke.GetClipboardSequenceNumber();
        SendCtrlKey('C');
        Task.Run(async () =>
        {
            for (int i = 0; i < 10; i++)
            {
                await Task.Delay(40);
                if (PInvoke.GetClipboardSequenceNumber() != before) break;
            }
            RunOnUi(() =>
            {
                var text = ReadClipboardText();
                if (!string.IsNullOrWhiteSpace(text))
                {
                    NoteWindow.AppendLine(text);
                    NoteWindow.ShowNote();
                }
                else if (TryReadClipboardBitmap() is { } bmp)
                {
                    _ = Task.Run(async () =>
                    {
                        try
                        {
                            var lines = await WinOcr.RecognizeAsync(bmp);
                            var ocrText = WinOcr.FormattedText(lines).Text.Trim();
                            if (!string.IsNullOrEmpty(ocrText))
                            {
                                RunOnUi(() =>
                                {
                                    NoteWindow.AppendLine(ocrText);
                                    NoteWindow.ShowNote();
                                });
                            }
                        }
                        finally
                        {
                            bmp.Dispose();
                        }
                    });
                }
            });
        });
    }

    public static void PinItem(CaptureItem item)
    {
        if (hidden)
        {
            hidden = false;
            foreach (var pin in pins) pin.SetHidden(false);
        }
        var window = new PinWindow(CaptureItem.CloneBitmap(item.Image), opacity, passThrough);
        pins.Add(window);
        window.Closed += () => pins.Remove(window);
    }

    public static void PinBitmap(Bitmap bmp, string title)
    {
        var item = Remember(bmp, title, pin: false);
        PinItem(item);
    }

    public static CaptureItem Remember(Bitmap bitmap, string title, bool pin)
    {
        var item = new CaptureItem(bitmap, title);
        history.Insert(0, item);
        while (history.Count > 30)
        {
            var last = history[^1];
            history.RemoveAt(history.Count - 1);
            last.Image.Dispose();
        }
        if (pin) PinItem(item);
        return item;
    }

    public static void UpdateHistoryFromEditor(CaptureItem item, Bitmap edited, string title)
    {
        item.Image.Dispose();
        item.Image = CaptureItem.CloneBitmap(edited);
        item.Title = title;
        item.Date = DateTime.Now;
        history.Remove(item);
        history.Insert(0, item);
    }

    // ---------- screenshot / recording ----------

    static void FocusActiveScreenshot()
    {
        if (Picker != null && !Picker.Handle.IsNull)
        {
            PInvoke.SetForegroundWindow(Picker.Handle);
            return;
        }
        if (Editor != null && !Editor.Handle.IsNull)
        {
            PInvoke.SetForegroundWindow(Editor.Handle);
        }
    }

    static void StartScreenshotPicker(bool includeSubRegions = false)
    {
        if (Picker != null || Editor != null)
        {
            FocusActiveScreenshot();
            return;
        }
        new ScreenshotPicker(PickerMode.Screenshot, outcome =>
        {
            if (outcome == null) return;
            var item = Remember(outcome.Image, outcome.Title, pin: false);
            outcome.Image.Dispose();
            RectangleF? initialCrop = null;
            if (outcome.CropBounds is { } cb)
            {
                initialCrop = new RectangleF(
                    cb.X - outcome.Bounds.X,
                    cb.Y - outcome.Bounds.Y,
                    cb.Width,
                    cb.Height);
            }
            ScreenshotEditor.Open(item, fullScreen: false, anchor: outcome.Bounds, initialCrop: initialCrop);
        }, includeSubRegions: includeSubRegions);
    }

    static void CaptureFullScreen()
    {
        if (Picker != null || Editor != null)
        {
            FocusActiveScreenshot();
            return;
        }
        if (!PInvoke.GetCursorPos(out var point)) return;
        var monitor = PInvoke.MonitorFromPoint(point, MONITOR_FROM_FLAGS.MONITOR_DEFAULTTONEAREST);
        var info = new MONITORINFO { cbSize = (uint)Marshal.SizeOf<MONITORINFO>() };
        if (!PInvoke.GetMonitorInfo(monitor, ref info)) return;
        var rect = info.rcMonitor;
        int width = rect.right - rect.left;
        int height = rect.bottom - rect.top;
        if (width < 2 || height < 2) return;
        var bitmap = new Bitmap(width, height, PixelFormat.Format32bppArgb);
        using (var graphics = Graphics.FromImage(bitmap))
        {
            graphics.CopyFromScreen(rect.left, rect.top, 0, 0, new Size(width, height), CopyPixelOperation.SourceCopy);
        }
        TrySavePng(bitmap, pictures: true);
        var item = Remember(bitmap, "整个屏幕", pin: false);
        bitmap.Dispose();
        ScreenshotEditor.Open(
            item,
            fullScreen: true,
            anchor: Rectangle.FromLTRB(rect.left, rect.top, rect.right, rect.bottom));
    }

    static void StartRecordPicker()
    {
        if (Picker != null || Editor != null)
        {
            FocusActiveScreenshot();
            return;
        }
        new ScreenshotPicker(PickerMode.Record, outcome =>
        {
            if (outcome == null) return;
            var bounds = outcome.Bounds;
            outcome.Image.Dispose();
            StartRecording(bounds);
        });
    }

    static void StartRecordingWholeScreen()
    {
        if (Picker != null || Editor != null)
        {
            FocusActiveScreenshot();
            return;
        }
        if (!PInvoke.GetCursorPos(out var point)) return;
        var monitor = PInvoke.MonitorFromPoint(point, MONITOR_FROM_FLAGS.MONITOR_DEFAULTTONEAREST);
        var info = new MONITORINFO { cbSize = (uint)Marshal.SizeOf<MONITORINFO>() };
        if (!PInvoke.GetMonitorInfo(monitor, ref info)) return;
        var rect = info.rcMonitor;
        StartRecording(Rectangle.FromLTRB(rect.left, rect.top, rect.right, rect.bottom));
    }

    static void StartRecording(Rectangle rect)
    {
        if (rect.Width < 4 || rect.Height < 4) return;
        if (recorder != null) StopRecording();
        var path = Path.Combine(MediaFolder(pictures: false), $"录屏 {DateTime.Now:yyyy-MM-dd HH-mm-ss}.avi");
        recorder = new Recorder(rect, path);
        PInvoke.SetTimer(messageWindow, 1, 67, null);
    }

    static void StopRecording()
    {
        if (recorder == null) return;
        PInvoke.KillTimer(messageWindow, 1);
        recorder.Stop();
        recorder = null;
    }

    public static void CloseEditor()
    {
        if (Editor != null) Editor.Close();
    }

    // ---------- clipboard ----------

    static void RememberClipboard()
    {
        var sequence = PInvoke.GetClipboardSequenceNumber();
        if (sequence == clipboardSequence) return;
        clipboardSequence = sequence;
        if (sequence == suppressClipboardSequence)
        {
            suppressClipboardSequence = 0;
            return;
        }
        var image = ReadClipboard();
        if (image != null)
        {
            Remember(image, "剪贴板", pin: settings.AutoPinClipboard);
            image.Dispose();
            return;
        }
        if (settings.AutoCollectNote)
        {
            var text = ReadClipboardText();
            if (!string.IsNullOrWhiteSpace(text))
            {
                NoteWindow.AppendLine(text);
            }
        }
    }

    public static Bitmap? TryReadClipboardBitmap() => ReadClipboard();

    static unsafe Bitmap? ReadClipboard()
    {
        if (!PInvoke.IsClipboardFormatAvailable(CfDib)) return null;
        if (!PInvoke.OpenClipboard(messageWindow)) return null;
        try
        {
            var handle = PInvoke.GetClipboardData(CfDib);
            if (handle.IsNull) return null;
            var memory = (HGLOBAL)(IntPtr)handle;
            var data = (byte*)PInvoke.GlobalLock(memory);
            if (data == null) return null;
            var header = (BITMAPINFOHEADER*)data;
            var width = header->biWidth;
            var height = Math.Abs(header->biHeight);
            if (width < 2 || height < 2)
            {
                PInvoke.GlobalUnlock(memory);
                return null;
            }
            var bitmap = new Bitmap(width, height, PixelFormat.Format32bppArgb);
            var pixels = bitmap.LockBits(new Rectangle(0, 0, width, height), ImageLockMode.WriteOnly, PixelFormat.Format32bppArgb);
            var source = data + header->biSize;
            var stride = ((width * header->biBitCount + 31) / 32) * 4;
            var bottomUp = header->biHeight > 0;
            for (var y = 0; y < height; y++)
            {
                var from = bottomUp ? height - 1 - y : y;
                Buffer.MemoryCopy(source + from * stride, (byte*)pixels.Scan0 + y * pixels.Stride, pixels.Stride, Math.Min(stride, pixels.Stride));
            }
            bitmap.UnlockBits(pixels);
            PInvoke.GlobalUnlock(memory);
            return bitmap;
        }
        finally
        {
            PInvoke.CloseClipboard();
        }
    }

    public static unsafe string? ReadClipboardText()
    {
        if (!PInvoke.IsClipboardFormatAvailable(CfUnicodeText)) return null;
        if (!PInvoke.OpenClipboard(messageWindow)) return null;
        try
        {
            var handle = PInvoke.GetClipboardData(CfUnicodeText);
            if (handle.IsNull) return null;
            var memory = (HGLOBAL)(IntPtr)handle;
            var ptr = (char*)PInvoke.GlobalLock(memory);
            if (ptr == null) return null;
            try
            {
                return Marshal.PtrToStringUni((nint)ptr);
            }
            finally
            {
                PInvoke.GlobalUnlock(memory);
            }
        }
        finally
        {
            PInvoke.CloseClipboard();
        }
    }

    public static unsafe void WriteTextToClipboard(string text, string? htmlFragment = null)
    {
        if (!PInvoke.OpenClipboard(messageWindow)) return;
        try
        {
            PInvoke.EmptyClipboard();
            var bytes = Encoding.Unicode.GetBytes(text + "\0");
            var mem = PInvoke.GlobalAlloc(GLOBAL_ALLOC_FLAGS.GMEM_MOVEABLE, (nuint)bytes.Length);
            var dest = (byte*)PInvoke.GlobalLock(mem);
            Marshal.Copy(bytes, 0, (nint)dest, bytes.Length);
            PInvoke.GlobalUnlock(mem);
            var owned = PInvoke.SetClipboardData(CfUnicodeText, (HANDLE)(IntPtr)mem);
            if (owned.IsNull) PInvoke.GlobalFree(mem);

            if (!string.IsNullOrEmpty(htmlFragment))
            {
                uint htmlFormatId;
                fixed (char* fmtName = "HTML Format")
                {
                    htmlFormatId = PInvoke.RegisterClipboardFormat(fmtName);
                }
                if (htmlFormatId != 0)
                {
                    var payload = BuildWindowsHtmlClipboardPayload(htmlFragment);
                    var hMem = PInvoke.GlobalAlloc(GLOBAL_ALLOC_FLAGS.GMEM_MOVEABLE, (nuint)payload.Length);
                    var hDest = (byte*)PInvoke.GlobalLock(hMem);
                    Marshal.Copy(payload, 0, (nint)hDest, payload.Length);
                    PInvoke.GlobalUnlock(hMem);
                    var hOwned = PInvoke.SetClipboardData(htmlFormatId, (HANDLE)(IntPtr)hMem);
                    if (hOwned.IsNull) PInvoke.GlobalFree(hMem);
                }
            }
        }
        finally
        {
            PInvoke.CloseClipboard();
        }
        clipboardSequence = PInvoke.GetClipboardSequenceNumber();
        suppressClipboardSequence = clipboardSequence;
    }

    static byte[] BuildWindowsHtmlClipboardPayload(string fragment)
    {
        const string headerTpl = "Version:0.9\r\nStartHTML:{0:0000000000}\r\nEndHTML:{1:0000000000}\r\nStartFragment:{2:0000000000}\r\nEndFragment:{3:0000000000}\r\n";
        const string prefix = "<html><body><!--StartFragment-->";
        const string suffix = "<!--EndFragment--></body></html>";
        string sampleHeader = string.Format(headerTpl, 0, 0, 0, 0);
        int startHtml = Encoding.UTF8.GetByteCount(sampleHeader);
        int startFrag = startHtml + Encoding.UTF8.GetByteCount(prefix);
        int endFrag = startFrag + Encoding.UTF8.GetByteCount(fragment);
        int endHtml = endFrag + Encoding.UTF8.GetByteCount(suffix);
        string full = string.Format(headerTpl, startHtml, endHtml, startFrag, endFrag) + prefix + fragment + suffix + "\0";
        return Encoding.UTF8.GetBytes(full);
    }

    public static unsafe void PutImageOnClipboard(Bitmap bitmap, bool suppressListener)
    {
        PutOnClipboard(bitmap);
        clipboardSequence = PInvoke.GetClipboardSequenceNumber();
        if (suppressListener) suppressClipboardSequence = clipboardSequence;
    }

    static unsafe void PutOnClipboard(Bitmap bitmap)
    {
        var rect = new Rectangle(0, 0, bitmap.Width, bitmap.Height);
        var data = bitmap.LockBits(rect, ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        try
        {
            var header = Marshal.SizeOf<BITMAPINFOHEADER>();
            var bytes = header + data.Stride * bitmap.Height;
            var mem = PInvoke.GlobalAlloc(GLOBAL_ALLOC_FLAGS.GMEM_MOVEABLE, (nuint)bytes);
            var dest = (byte*)PInvoke.GlobalLock(mem);
            var info = (BITMAPINFOHEADER*)dest;
            *info = new BITMAPINFOHEADER
            {
                biSize = (uint)header,
                biWidth = bitmap.Width,
                biHeight = bitmap.Height,
                biPlanes = 1,
                biBitCount = 32,
                biCompression = 0,
            };
            var source = (byte*)data.Scan0;
            var target = dest + header;
            for (var y = 0; y < bitmap.Height; y++)
            {
                Buffer.MemoryCopy(
                    source + (bitmap.Height - 1 - y) * data.Stride,
                    target + y * data.Stride,
                    data.Stride,
                    data.Stride);
            }
            PInvoke.GlobalUnlock(mem);
            if (!PInvoke.OpenClipboard(messageWindow))
            {
                PInvoke.GlobalFree(mem);
                return;
            }
            PInvoke.EmptyClipboard();
            var owned = PInvoke.SetClipboardData(CfDib, (HANDLE)(IntPtr)mem);
            if (owned.IsNull) PInvoke.GlobalFree(mem);
            PInvoke.CloseClipboard();
        }
        finally
        {
            bitmap.UnlockBits(data);
        }
    }

    static unsafe bool CaretIsVisible()
    {
        var foreground = PInvoke.GetForegroundWindow();
        uint processId;
        var thread = PInvoke.GetWindowThreadProcessId(foreground, &processId);
        var info = new GUITHREADINFO { cbSize = (uint)Marshal.SizeOf<GUITHREADINFO>() };
        if (!PInvoke.GetGUIThreadInfo(thread, ref info)) return false;
        if (info.hwndCaret != HWND.Null) return true;
        if (info.hwndFocus == HWND.Null) return false;
        Span<char> name = stackalloc char[128];
        var length = PInvoke.GetClassName(info.hwndFocus, name);
        var className = new string(name[..Math.Max(0, length)]);
        return className.Contains("Edit", StringComparison.OrdinalIgnoreCase);
    }

    static void SendCtrlKey(char key)
    {
        INPUT[] inputs =
        [
            Key(VIRTUAL_KEY.VK_CONTROL, false),
            Key((VIRTUAL_KEY)key, false),
            Key((VIRTUAL_KEY)key, true),
            Key(VIRTUAL_KEY.VK_CONTROL, true),
        ];
        unsafe
        {
            fixed (INPUT* p = inputs)
            {
                PInvoke.SendInput((uint)inputs.Length, p, Marshal.SizeOf<INPUT>());
            }
        }
    }

    static INPUT Key(VIRTUAL_KEY key, bool up) => new()
    {
        type = INPUT_TYPE.INPUT_KEYBOARD,
        Anonymous = new INPUT._Anonymous_e__Union
        {
            ki = new KEYBDINPUT
            {
                wVk = key,
                dwFlags = up ? KEYBD_EVENT_FLAGS.KEYEVENTF_KEYUP : 0,
            },
        },
    };

    // ---------- files & settings ----------

    public static string MediaFolder(bool pictures)
    {
        var root = Environment.GetFolderPath(pictures
            ? Environment.SpecialFolder.MyPictures
            : Environment.SpecialFolder.MyVideos);
        var folder = Path.Combine(root, AppName);
        Directory.CreateDirectory(folder);
        return folder;
    }

    static void MigrateLegacyData()
    {
        foreach (var special in new[]
        {
            Environment.SpecialFolder.MyPictures,
            Environment.SpecialFolder.MyVideos,
            Environment.SpecialFolder.MyDocuments,
        })
        {
            var root = Environment.GetFolderPath(special);
            if (string.IsNullOrEmpty(root)) continue;
            var old = Path.Combine(root, "贴图工具");
            var next = Path.Combine(root, AppName);
            if (Directory.Exists(old) && !Directory.Exists(next))
            {
                try { Directory.Move(old, next); } catch { }
            }
        }
    }

    static string TrySavePng(Bitmap bitmap, bool pictures)
    {
        var folder = MediaFolder(pictures);
        var stamp = DateTime.Now.ToString("yyyy-MM-dd HH-mm-ss");
        var path = Path.Combine(folder, $"截图 {stamp}.png");
        int suffix = 2;
        while (File.Exists(path))
        {
            path = Path.Combine(folder, $"截图 {stamp}-{suffix}.png");
            suffix++;
        }
        bitmap.Save(path, ImageFormat.Png);
        return path;
    }

    static string SettingsPath()
    {
        var root = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
        return Path.Combine(root, AppName, "settings.json");
    }

    static AppSettings LoadSettings()
    {
        try
        {
            var path = SettingsPath();
            if (!File.Exists(path))
            {
                var root = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
                var legacy = Path.Combine(root, "贴图工具", "settings.json");
                if (File.Exists(legacy)) path = legacy;
            }
            if (File.Exists(path))
            {
                return JsonSerializer.Deserialize<AppSettings>(File.ReadAllText(path)) ?? new AppSettings();
            }
        }
        catch
        {
        }
        return new AppSettings();
    }

    public static void SaveSettings()
    {
        try
        {
            var path = SettingsPath();
            Directory.CreateDirectory(Path.GetDirectoryName(path)!);
            File.WriteAllText(path, JsonSerializer.Serialize(settings));
        }
        catch
        {
        }
    }

    static void StartScreenshotWatcher()
    {
        try
        {
            var dir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.MyPictures), "Screenshots");
            if (!Directory.Exists(dir)) return;
            screenshotWatcher = new FileSystemWatcher(dir, "*.png")
            {
                IncludeSubdirectories = false,
                NotifyFilter = NotifyFilters.FileName | NotifyFilters.LastWrite,
                EnableRaisingEvents = true,
            };
            screenshotWatcher.Created += (_, e) => HandleScreenshotFile(e.FullPath);
            screenshotWatcher.Renamed += (_, e) => HandleScreenshotFile(e.FullPath);
        }
        catch
        {
        }
    }

    static void HandleScreenshotFile(string path)
    {
        Task.Run(async () =>
        {
            try
            {
                await Task.Delay(350);
                using var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
                using var temp = new Bitmap(fs);
                var clone = CaptureItem.CloneBitmap(temp);
                RunOnUi(() =>
                {
                    Remember(clone, Path.GetFileName(path), settings.AutoPinScreenshots);
                    clone.Dispose();
                });
            }
            catch
            {
            }
        });
    }

    public static void RunOnUi(Action action)
    {
        uiActions.Enqueue(action);
        PInvoke.PostMessage(messageWindow, WmInvoke, 0, 0);
    }

    static void DrainUiActions()
    {
        while (uiActions.TryDequeue(out var action))
        {
            try { action(); } catch { }
        }
    }

    // ---------- launch at login ----------

    const string RunKeyPath = @"Software\Microsoft\Windows\CurrentVersion\Run";

    static bool LaunchAtLoginEnabled()
    {
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(RunKeyPath);
            return !string.IsNullOrEmpty(key?.GetValue(AppName) as string);
        }
        catch
        {
            return false;
        }
    }

    static void SetLaunchAtLogin(bool enabled)
    {
        try
        {
            using var key = Registry.CurrentUser.CreateSubKey(RunKeyPath);
            if (enabled)
            {
                var path = Environment.ProcessPath;
                if (!string.IsNullOrEmpty(path)) key.SetValue(AppName, $"\"{path}\"");
            }
            else
            {
                key.DeleteValue(AppName, throwOnMissingValue: false);
            }
        }
        catch
        {
        }
    }

    // ---------- tray ----------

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

    static HICON CreateTrayIcon(bool withBadge)
    {
        using var bitmap = new Bitmap(32, 32);
        using (var g = Graphics.FromImage(bitmap))
        {
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.Clear(Color.Transparent);
            using var bg = RoundedRect(new RectangleF(1, 1, 30, 30), 8);
            using var bgBrush = new LinearGradientBrush(new PointF(2, 2), new PointF(30, 30), Color.FromArgb(74, 93, 255), Color.FromArgb(20, 26, 82));
            g.FillPath(bgBrush, bg);
            using var card = RoundedRect(new RectangleF(7, 8, 19, 15), 4);
            g.FillPath(Brushes.White, card);
            using var red = new Pen(Color.FromArgb(255, 59, 48), 2.4f) { LineJoin = LineJoin.Round, StartCap = LineCap.Round, EndCap = LineCap.Round };
            using var mark = RoundedRect(new RectangleF(9.5f, 11.5f, 9.5f, 7.5f), 2);
            g.DrawPath(red, mark);
            g.DrawLine(red, 24f, 22.5f, 19.5f, 19.5f);
            if (withBadge)
            {
                using var halo = new SolidBrush(Color.White);
                g.FillEllipse(halo, 18, 1, 13, 13);
                using var dot = new SolidBrush(Color.FromArgb(255, 59, 48));
                g.FillEllipse(dot, 20.5f, 3.5f, 8f, 8f);
            }
        }
        return (HICON)bitmap.GetHicon();
    }

    static void AddTrayIcon()
    {
        trayIcon = CreateTrayIcon(false);
        trayIconBadge = CreateTrayIcon(true);
        var data = new NOTIFYICONDATAW
        {
            cbSize = (uint)Marshal.SizeOf<NOTIFYICONDATAW>(),
            hWnd = messageWindow,
            uID = 1,
            uFlags = NOTIFY_ICON_DATA_FLAGS.NIF_MESSAGE | NOTIFY_ICON_DATA_FLAGS.NIF_ICON | NOTIFY_ICON_DATA_FLAGS.NIF_TIP,
            uCallbackMessage = TrayMessage,
            hIcon = trayIcon,
            szTip = AppName,
        };
        PInvoke.Shell_NotifyIcon(NOTIFY_ICON_MESSAGE.NIM_ADD, data);
    }

    public static void RefreshTrayUpdateState()
    {
        if (messageWindow.IsNull) return;
        var version = UpdateChecker.AvailableVersion;
        bool hasUpdate = !string.IsNullOrWhiteSpace(version);
        var data = new NOTIFYICONDATAW
        {
            cbSize = (uint)Marshal.SizeOf<NOTIFYICONDATAW>(),
            hWnd = messageWindow,
            uID = 1,
            uFlags = NOTIFY_ICON_DATA_FLAGS.NIF_ICON | NOTIFY_ICON_DATA_FLAGS.NIF_TIP,
            hIcon = hasUpdate ? trayIconBadge : trayIcon,
            szTip = hasUpdate ? $"{AppName} · 发现新版本 v{version}" : AppName,
        };
        PInvoke.Shell_NotifyIcon(NOTIFY_ICON_MESSAGE.NIM_MODIFY, data);
    }

    public static void ShowUpdateBalloon(string version, string notes)
    {
        if (messageWindow.IsNull) return;
        var body = string.IsNullOrWhiteSpace(notes) ? "点击托盘图标查看并更新" : notes.Trim();
        if (body.Length > 200) body = body[..197] + "…";
        var data = new NOTIFYICONDATAW
        {
            cbSize = (uint)Marshal.SizeOf<NOTIFYICONDATAW>(),
            hWnd = messageWindow,
            uID = 1,
            uFlags = NOTIFY_ICON_DATA_FLAGS.NIF_INFO,
            szInfo = body,
            szInfoTitle = $"发现新版本 v{version}",
            dwInfoFlags = NOTIFY_ICON_INFOTIP_FLAGS.NIIF_INFO,
        };
        data.Anonymous.uTimeout = 10000;
        PInvoke.Shell_NotifyIcon(NOTIFY_ICON_MESSAGE.NIM_MODIFY, data);
    }

    static string Labeled(string title, HotkeyAction action)
    {
        var key = HotkeyManager.DisplayOf(action);
        return key == "未设置" ? title : $"{title}\t{key}";
    }

    static unsafe void ShowTrayMenu()
    {
        var menu = PInvoke.CreatePopupMenu();
        AddMenuItem(menu, MENU_ITEM_FLAGS.MF_STRING, 2, Labeled("截图", HotkeyAction.Capture));
        AddMenuItem(menu, MENU_ITEM_FLAGS.MF_STRING, 6, Labeled("区块截图", HotkeyAction.CaptureBlock));
        AddMenuItem(menu, MENU_ITEM_FLAGS.MF_STRING, 3, Labeled("截取整个屏幕", HotkeyAction.CaptureScreen));
        AddMenuItem(menu, MENU_ITEM_FLAGS.MF_STRING, 1, Labeled("贴上最近的图片", HotkeyAction.Pin));
        AddMenuItem(menu, MENU_ITEM_FLAGS.MF_STRING, 4, Labeled(recorder == null ? "开始录制…" : "停止录制", HotkeyAction.Record));
        AddMenuItem(menu, MENU_ITEM_FLAGS.MF_STRING, 5, "录制整个屏幕");

        var recent = PInvoke.CreatePopupMenu();
        if (history.Count == 0)
        {
            AddMenuItem(recent, MENU_ITEM_FLAGS.MF_STRING | MENU_ITEM_FLAGS.MF_GRAYED, 0, "还没有截图或复制的图片");
        }
        else
        {
            int count = Math.Min(history.Count, 12);
            for (int i = 0; i < count; i++)
            {
                var item = history[i];
                AddMenuItem(recent, MENU_ITEM_FLAGS.MF_STRING, (nuint)(100 + i), $"{ShortTitle(item.Title)}  {item.Date:HH:mm:ss}");
            }
            AddMenuItem(recent, MENU_ITEM_FLAGS.MF_SEPARATOR, 0, null);
            AddMenuItem(recent, MENU_ITEM_FLAGS.MF_STRING, 90, "清空列表");
        }
        AddMenuItem(recent, MENU_ITEM_FLAGS.MF_SEPARATOR, 0, null);
        AddMenuItem(recent, MENU_ITEM_FLAGS.MF_STRING, 91, "从文件贴上…");
        AppendSubmenu(menu, recent, "最近的图片");

        AddMenuItem(menu, MENU_ITEM_FLAGS.MF_SEPARATOR, 0, null);
        AddMenuItem(menu, MENU_ITEM_FLAGS.MF_STRING, 55, Labeled("翻译面板", HotkeyAction.TranslatePanel));
        AddMenuItem(menu, MENU_ITEM_FLAGS.MF_STRING, 50, Labeled(NoteWindow.IsVisible ? "隐藏速记" : "打开速记", HotkeyAction.QuickNote));

        if (pins.Count > 0)
        {
            AddMenuItem(menu, MENU_ITEM_FLAGS.MF_SEPARATOR, 0, null);
            AddMenuItem(menu, MENU_ITEM_FLAGS.MF_STRING, 30, Labeled(hidden ? "显示所有贴图" : "暂时隐藏所有贴图", HotkeyAction.ToggleHidden));
            AddMenuItem(menu, MENU_ITEM_FLAGS.MF_STRING, 31, "关闭所有贴图");
            AddMenuItem(menu, MENU_ITEM_FLAGS.MF_STRING, 32, Labeled(passThrough ? "关闭鼠标穿透" : "开启鼠标穿透", HotkeyAction.PassThrough));
            AddMenuItem(menu, MENU_ITEM_FLAGS.MF_STRING, 33, Labeled("降低透明度", HotkeyAction.OpacityDown));
            AddMenuItem(menu, MENU_ITEM_FLAGS.MF_STRING, 34, Labeled("提高透明度", HotkeyAction.OpacityUp));
        }

        AddMenuItem(menu, MENU_ITEM_FLAGS.MF_SEPARATOR, 0, null);
        if (HotkeyManager.FailedActions.Count > 0)
        {
            AddMenuItem(menu, MENU_ITEM_FLAGS.MF_STRING | MENU_ITEM_FLAGS.MF_GRAYED, 0, "有快捷键未注册，请到设置中修改");
        }
        if (UpdateChecker.AvailableVersion is { } newVer)
        {
            AddMenuItem(menu, MENU_ITEM_FLAGS.MF_STRING, 42, $"发现新版本 v{newVer}…");
        }

        var settingsMenu = PInvoke.CreatePopupMenu();
        AddMenuItem(settingsMenu, MENU_ITEM_FLAGS.MF_STRING, 57, "翻译接口设置…");
        AddMenuItem(settingsMenu, MENU_ITEM_FLAGS.MF_STRING, 53, "AI 接口与整理设置…");
        AddMenuItem(settingsMenu, MENU_ITEM_FLAGS.MF_STRING, 54, "快捷键设置…");
        AddMenuItem(settingsMenu, MENU_ITEM_FLAGS.MF_SEPARATOR, 0, null);
        AddMenuItem(settingsMenu, MENU_ITEM_FLAGS.MF_STRING, 51, "AI 整理速记…");
        AddMenuItem(settingsMenu, MENU_ITEM_FLAGS.MF_STRING, 52, "恢复 AI 整理前的内容");
        AddMenuItem(settingsMenu, MENU_ITEM_FLAGS.MF_SEPARATOR, 0, null);
        AddMenuItem(settingsMenu, MENU_ITEM_FLAGS.MF_STRING | (settings.AutoPinClipboard ? MENU_ITEM_FLAGS.MF_CHECKED : 0), 20, "剪贴板新图自动贴上");
        AddMenuItem(settingsMenu, MENU_ITEM_FLAGS.MF_STRING | (settings.AutoPinScreenshots ? MENU_ITEM_FLAGS.MF_CHECKED : 0), 21, "系统新截图自动贴上");
        AddMenuItem(settingsMenu, MENU_ITEM_FLAGS.MF_STRING | (settings.AutoCollectNote ? MENU_ITEM_FLAGS.MF_CHECKED : 0), 23, "复制即记到速记");
        AddMenuItem(settingsMenu, MENU_ITEM_FLAGS.MF_STRING, 56, Labeled("复制选中内容记到速记", HotkeyAction.CollectToNote));
        AddMenuItem(settingsMenu, MENU_ITEM_FLAGS.MF_SEPARATOR, 0, null);
        AddMenuItem(settingsMenu, MENU_ITEM_FLAGS.MF_STRING | (LaunchAtLoginEnabled() ? MENU_ITEM_FLAGS.MF_CHECKED : 0), 22, "开机自动启动");
        AddMenuItem(settingsMenu, MENU_ITEM_FLAGS.MF_SEPARATOR, 0, null);
        AddMenuItem(settingsMenu, MENU_ITEM_FLAGS.MF_STRING, 40, "怎么使用");
        AddMenuItem(settingsMenu, MENU_ITEM_FLAGS.MF_STRING, 42, "检查更新…");
        AppendSubmenu(menu, settingsMenu, "设置与帮助");

        AddMenuItem(menu, MENU_ITEM_FLAGS.MF_SEPARATOR, 0, null);
        AddMenuItem(menu, MENU_ITEM_FLAGS.MF_STRING, 41, "退出");

        PInvoke.GetCursorPos(out var point);
        PInvoke.SetForegroundWindow(messageWindow);
        int command = PInvoke.TrackPopupMenuEx(menu, 0x0100, point.X, point.Y, messageWindow, null);
        PInvoke.DestroyMenu(menu);
        switch (command)
        {
            case 1: PinLatest(); break;
            case 2: StartScreenshotPicker(includeSubRegions: false); break;
            case 6: StartScreenshotPicker(includeSubRegions: true); break;
            case 3: CaptureFullScreen(); break;
            case 4: if (recorder != null) StopRecording(); else StartRecordPicker(); break;
            case 5: StartRecordingWholeScreen(); break;
            case 20: settings.AutoPinClipboard = !settings.AutoPinClipboard; SaveSettings(); break;
            case 21: settings.AutoPinScreenshots = !settings.AutoPinScreenshots; SaveSettings(); break;
            case 22: SetLaunchAtLogin(!LaunchAtLoginEnabled()); break;
            case 23: settings.AutoCollectNote = !settings.AutoCollectNote; SaveSettings(); break;
            case 50: NoteWindow.Toggle(); break;
            case 51: OrganizeNote(); break;
            case 52: NoteWindow.RestoreBeforeAi(); break;
            case 53: AiSettingsWindow.Open(1); break;
            case 54: HotkeySettingsWindow.Open(); break;
            case 55: TranslationPanelWindow.Toggle(); break;
            case 56: CollectSelectionToNote(); break;
            case 57: AiSettingsWindow.Open(0); break;
            case 30:
                hidden = !hidden;
                foreach (var p in pins) p.SetHidden(hidden);
                break;
            case 31:
                foreach (var p in pins.ToArray()) p.CloseFromMenu();
                break;
            case 32:
                passThrough = !passThrough;
                foreach (var p in pins) p.SetPassThrough(passThrough);
                break;
            case 33: SetOpacity(opacity - 0.1f); break;
            case 34: SetOpacity(opacity + 0.1f); break;
            case 40: ShowHelp(); break;
            case 42: UpdateChecker.CheckManually(); break;
            case 41:
                StopRecording();
                NoteWindow.SaveNow();
                TranslationPanelWindow.Current?.SaveFrame();
                PInvoke.Shell_NotifyIcon(NOTIFY_ICON_MESSAGE.NIM_DELETE, new NOTIFYICONDATAW
                {
                    cbSize = (uint)Marshal.SizeOf<NOTIFYICONDATAW>(),
                    hWnd = messageWindow,
                    uID = 1,
                });
                PInvoke.PostQuitMessage(0);
                break;
            case 90:
                foreach (var item in history) item.Image.Dispose();
                history.Clear();
                break;
            case 91:
                OpenImageFileToPin();
                break;
            default:
                if (command >= 100 && command < 100 + history.Count) PinItem(history[command - 100]);
                break;
        }
    }

    static unsafe void OpenImageFileToPin()
    {
        var buf = new char[1024];
        const string filter = "图片文件\0*.png;*.jpg;*.jpeg;*.bmp;*.webp\0全部文件\0*.*\0\0";
        fixed (char* pFile = buf)
        fixed (char* pFilter = filter)
        {
            var ofn = new OPENFILENAMEW
            {
                lStructSize = (uint)Marshal.SizeOf<OPENFILENAMEW>(),
                hwndOwner = messageWindow,
                lpstrFilter = pFilter,
                lpstrFile = pFile,
                nMaxFile = (uint)buf.Length,
                Flags = OPEN_FILENAME_FLAGS.OFN_FILEMUSTEXIST | OPEN_FILENAME_FLAGS.OFN_PATHMUSTEXIST,
            };
            if (!PInvoke.GetOpenFileName(ref ofn)) return;
            int end = Array.IndexOf(buf, '\0');
            var path = new string(buf, 0, end < 0 ? buf.Length : end);
            try
            {
                using var bmp = new Bitmap(path);
                PinBitmap(bmp, Path.GetFileName(path));
            }
            catch (Exception ex)
            {
                PInvoke.MessageBox(messageWindow, "无法打开图片：" + ex.Message, AppName, MESSAGEBOX_STYLE.MB_OK | MESSAGEBOX_STYLE.MB_ICONERROR);
            }
        }
    }

    static string ShortTitle(string title) => title.Length <= 24 ? title : title[..24] + "…";

    static void OrganizeNote()
    {
        if (!AiClient.IsConfigured())
        {
            PInvoke.MessageBox(
                messageWindow,
                "请先在托盘菜单「设置与帮助 → AI 接口与整理设置…」里填写接口地址和模型。",
                "AI 整理",
                MESSAGEBOX_STYLE.MB_OK | MESSAGEBOX_STYLE.MB_ICONINFORMATION);
            AiSettingsWindow.Open();
            return;
        }
        var text = NoteWindow.GetText();
        if (string.IsNullOrWhiteSpace(text))
        {
            PInvoke.MessageBox(
                messageWindow,
                "速记还是空的，先写点内容再整理。",
                "AI 整理",
                MESSAGEBOX_STYLE.MB_OK | MESSAGEBOX_STYLE.MB_ICONINFORMATION);
            return;
        }
        NoteWindow.LastBeforeAi = text;
        var instr = string.IsNullOrWhiteSpace(settings.AiInstruction) ? AppSettings.DefaultAiInstruction : settings.AiInstruction;
        var ep = AiClient.CurrentEndpoint();
        Task.Run(async () =>
        {
            try
            {
                var content = await AiClient.CompleteAsync(ep,
                [
                    AiMessage.System(instr),
                    AiMessage.User(AiMessagePart.FromText(text)),
                ]);
                RunOnUi(() => NoteWindow.ReplaceWithAi(content));
            }
            catch (Exception ex)
            {
                RunOnUi(() => PInvoke.MessageBox(
                    messageWindow,
                    "AI 整理失败：" + ex.Message,
                    "AI 整理",
                    MESSAGEBOX_STYLE.MB_OK | MESSAGEBOX_STYLE.MB_ICONERROR));
            }
        });
    }

    static void ShowHelp()
    {
        var cap = HotkeyManager.DisplayOf(HotkeyAction.Capture);
        var capBlock = HotkeyManager.DisplayOf(HotkeyAction.CaptureBlock);
        var full = HotkeyManager.DisplayOf(HotkeyAction.CaptureScreen);
        var pin = HotkeyManager.DisplayOf(HotkeyAction.Pin);
        var rec = HotkeyManager.DisplayOf(HotkeyAction.Record);
        var note = HotkeyManager.DisplayOf(HotkeyAction.QuickNote);
        var trans = HotkeyManager.DisplayOf(HotkeyAction.TranslatePanel);
        var collect = HotkeyManager.DisplayOf(HotkeyAction.CollectToNote);
        var text =
            $"浮图已启动（v{AppVersion}）：右下角托盘图标就是它，右键打开菜单。\n\n" +
            $"1. 截图：{cap} 截整窗或拖动框选；{capBlock} 区块截图（识别分栏与卡片，按住 Alt 截整窗）；{full} 截整屏。\n" +
            "2. 标注与识别：R 矩形 · O 椭圆 · A 箭头 · P 画笔 · T 文字 · F 填充 · V 放下工具。\n" +
            "   Ctrl+T（或工具栏「字」）识别文字并在图上框选复制；工具栏「译」内嵌翻译截图（右键可选目标语言）。\n" +
            $"3. 贴图：{pin} 贴到屏幕（光标在输入框里直接粘贴）。拖动移动，Ctrl+滚轮缩放，右键可识别图中文字。\n" +
            $"4. 翻译面板：{trans} 打开独立翻译窗口，支持粘贴即译、截图粘贴识别、对照与格式保留。\n" +
            $"5. 录屏与速记：{rec} 录屏；{note} 速记；{collect} 划词记到速记。\n\n" +
            "快捷键可在托盘「设置与帮助 → 快捷键设置…」中修改。";
        PInvoke.MessageBox(messageWindow, text, "浮图怎么用", MESSAGEBOX_STYLE.MB_OK | MESSAGEBOX_STYLE.MB_ICONINFORMATION);
    }

    static unsafe void AppendSubmenu(HMENU menu, HMENU submenu, string label)
    {
        fixed (char* text = label)
        {
            PInvoke.AppendMenu(menu, MENU_ITEM_FLAGS.MF_POPUP, unchecked((nuint)(long)(IntPtr)submenu), text);
        }
    }

    internal static unsafe HWND CreateRawWindow(
        WINDOW_EX_STYLE ex,
        string className,
        string title,
        WINDOW_STYLE style,
        int x, int y, int w, int h,
        HWND parent)
    {
        fixed (char* cls = className)
        fixed (char* txt = title)
        {
            return PInvoke.CreateWindowEx(
                ex, cls, txt, style,
                x, y, w, h, parent, HMENU.Null,
                PInvoke.GetModuleHandle(default(PCWSTR)), null);
        }
    }

    internal static unsafe HWND CreateControl(
        HWND parent,
        string className,
        string title,
        WINDOW_STYLE style,
        int x, int y, int w, int h,
        uint id)
    {
        fixed (char* cls = className)
        fixed (char* txt = title)
        {
            return PInvoke.CreateWindowEx(
                (WINDOW_EX_STYLE)0, cls, txt, style,
                x, y, w, h, parent, new HMENU((IntPtr)(nint)id),
                PInvoke.GetModuleHandle(default(PCWSTR)), null);
        }
    }

    internal static HWND CreatePopup(WINDOW_EX_STYLE ex, string title, int x, int y, int w, int h, HWND parent)
    {
        return CreateRawWindow(ex, "TietuWindow", title, WINDOW_STYLE.WS_POPUP, x, y, w, h, parent);
    }

    static unsafe void AddMenuItem(HMENU menu, MENU_ITEM_FLAGS flags, nuint id, string? label)
    {
        if (label == null) { PInvoke.AppendMenu(menu, flags, id, default(PCWSTR)); return; }
        fixed (char* text = label) PInvoke.AppendMenu(menu, flags, id, text);
    }
}

sealed class PinWindow
{
    const uint WmMouseMove = 0x0200;
    const uint WmLButtonDown = 0x0201;
    const uint WmLButtonUp = 0x0202;
    const uint WmRButtonUp = 0x0205;
    const uint WmMouseWheel = 0x020A;
    const uint WmKeyDown = 0x0100;
    const uint WmDestroy = 0x0002;

    public HWND Handle { get; }
    public event Action? Closed;
    readonly Bitmap source;
    float opacity;
    bool pass;
    float zoom = 1f;
    bool dragging;
    int dragX;
    int dragY;
    int originX;
    int originY;

    public PinWindow(Bitmap source, float opacity, bool pass)
    {
        this.source = source;
        this.opacity = opacity;
        this.pass = pass;
        if (!PInvoke.GetCursorPos(out var cursor)) cursor = default;
        var width = Math.Max(80, source.Width);
        var height = Math.Max(80, source.Height);
        Handle = Program.CreatePopup(
            ExStyle(),
            "贴图",
            cursor.X - width / 2,
            cursor.Y - height / 2,
            width,
            height,
            HWND.Null);
        Present();
        PInvoke.ShowWindow(Handle, SHOW_WINDOW_CMD.SW_SHOW);
    }

    WINDOW_EX_STYLE ExStyle()
    {
        var style = WINDOW_EX_STYLE.WS_EX_LAYERED | WINDOW_EX_STYLE.WS_EX_TOPMOST | WINDOW_EX_STYLE.WS_EX_TOOLWINDOW;
        if (pass) style |= WINDOW_EX_STYLE.WS_EX_TRANSPARENT;
        return style;
    }

    public void SetOpacity(float value) { opacity = value; Present(); }

    public void SetPassThrough(bool value)
    {
        pass = value;
        PInvoke.SetWindowLongPtr(Handle, WINDOW_LONG_PTR_INDEX.GWL_EXSTYLE, (nint)ExStyle());
        Present();
    }

    public void SetHidden(bool hidden)
    {
        PInvoke.ShowWindow(Handle, hidden ? SHOW_WINDOW_CMD.SW_HIDE : SHOW_WINDOW_CMD.SW_SHOW);
    }

    public void CloseFromMenu() => PInvoke.DestroyWindow(Handle);

    public LRESULT HandleMessage(uint msg, WPARAM wParam, LPARAM lParam)
    {
        switch (msg)
        {
            case WmLButtonDown:
                dragging = true;
                dragX = Low(lParam);
                dragY = High(lParam);
                PInvoke.GetWindowRect(Handle, out var start);
                originX = start.left;
                originY = start.top;
                PInvoke.SetCapture(Handle);
                PInvoke.SetFocus(Handle);
                return default;
            case WmMouseMove when dragging:
                var dx = Low(lParam) - dragX;
                var dy = High(lParam) - dragY;
                PInvoke.SetWindowPos(Handle, HWND.Null, originX + dx, originY + dy, 0, 0, SET_WINDOW_POS_FLAGS.SWP_NOSIZE | SET_WINDOW_POS_FLAGS.SWP_NOZORDER);
                return default;
            case WmLButtonUp:
                dragging = false;
                PInvoke.ReleaseCapture();
                return default;
            case WmRButtonUp:
                ShowContextMenu();
                return default;
            case WmMouseWheel:
                if ((wParam.Value & 0x0008) != 0)
                {
                    var delta = (short)((wParam.Value >> 16) & 0xFFFF);
                    zoom = Math.Clamp(zoom * (delta > 0 ? 1.1f : 1f / 1.1f), 0.1f, 8f);
                    Present();
                }
                return default;
            case WmKeyDown:
                OnKey((int)wParam.Value);
                return default;
            case WmDestroy:
                source.Dispose();
                Closed?.Invoke();
                return default;
        }
        return PInvoke.DefWindowProc(Handle, msg, wParam, lParam);
    }

    unsafe void ShowContextMenu()
    {
        var menu = PInvoke.CreatePopupMenu();
        AppendMenuItem(menu, 1, "复制图片");
        AppendMenuItem(menu, 4, "识别图中文字并复制");
        AppendMenuItem(menu, 5, "识别文字记到速记");
        AppendMenuItem(menu, 2, "保存为 PNG…");
        AppendMenuItem(menu, 0, null);
        AppendMenuItem(menu, 3, "关闭");
        PInvoke.GetCursorPos(out var pt);
        PInvoke.SetForegroundWindow(Handle);
        int cmd = PInvoke.TrackPopupMenuEx(menu, 0x0100, pt.X, pt.Y, Handle, null);
        PInvoke.DestroyMenu(menu);
        if (cmd == 1)
        {
            Program.PutImageOnClipboard(source, suppressListener: true);
        }
        else if (cmd is 4 or 5)
        {
            OcrPinImage(toNote: cmd == 5);
        }
        else if (cmd == 2)
        {
            var folder = Program.MediaFolder(pictures: true);
            var stamp = DateTime.Now.ToString("yyyy-MM-dd HH-mm-ss");
            var path = Path.Combine(folder, $"贴图 {stamp}.png");
            int suffix = 2;
            while (File.Exists(path))
            {
                path = Path.Combine(folder, $"贴图 {stamp}-{suffix}.png");
                suffix++;
            }
            source.Save(path, ImageFormat.Png);
        }
        else if (cmd == 3)
        {
            PInvoke.DestroyWindow(Handle);
        }
    }

    void OcrPinImage(bool toNote)
    {
        var clone = CaptureItem.CloneBitmap(source);
        _ = Task.Run(async () =>
        {
            try
            {
                var lines = await WinOcr.RecognizeAsync(clone);
                var formatted = WinOcr.FormattedText(lines);
                var text = formatted.Text.Trim();
                Program.RunOnUi(() =>
                {
                    if (string.IsNullOrEmpty(text))
                    {
                        PInvoke.MessageBox(Program.MessageWindow, "没有在图中识别出文字。", Program.AppName, MESSAGEBOX_STYLE.MB_OK | MESSAGEBOX_STYLE.MB_ICONINFORMATION);
                        return;
                    }
                    if (toNote)
                    {
                        NoteWindow.AppendLine(text);
                        NoteWindow.ShowNote();
                    }
                    else
                    {
                        Program.WriteTextToClipboard(text, formatted.Html);
                    }
                });
            }
            finally
            {
                clone.Dispose();
            }
        });
    }

    static unsafe void AppendMenuItem(HMENU menu, nuint id, string? label)
    {
        if (label == null) { PInvoke.AppendMenu(menu, MENU_ITEM_FLAGS.MF_SEPARATOR, 0, default(PCWSTR)); return; }
        fixed (char* text = label) PInvoke.AppendMenu(menu, MENU_ITEM_FLAGS.MF_STRING, id, text);
    }

    void OnKey(int key)
    {
        if (key == 0x1B) { PInvoke.DestroyWindow(Handle); return; }
        var step = (PInvoke.GetAsyncKeyState(0x10) & 0x8000) != 0 ? 10 : 1;
        var dx = key == 0x25 ? -step : key == 0x27 ? step : 0;
        var dy = key == 0x26 ? -step : key == 0x28 ? step : 0;
        if (dx == 0 && dy == 0) return;
        PInvoke.GetWindowRect(Handle, out var rect);
        PInvoke.SetWindowPos(Handle, HWND.Null, rect.left + dx, rect.top + dy, 0, 0, SET_WINDOW_POS_FLAGS.SWP_NOSIZE | SET_WINDOW_POS_FLAGS.SWP_NOZORDER);
    }

    void Present()
    {
        var width = Math.Max(40, (int)(source.Width * zoom));
        var height = Math.Max(40, (int)(source.Height * zoom));
        using var frame = new Bitmap(width, height, PixelFormat.Format32bppArgb);
        using (var g = Graphics.FromImage(frame))
        {
            g.Clear(Color.Transparent);
            g.InterpolationMode = InterpolationMode.HighQualityBicubic;
            g.DrawImage(source, 0, 0, width, height);
        }
        Layered.Show(Handle, frame, opacity);
    }

    static int Low(LPARAM value) => (short)(value.Value & 0xFFFF);
    static int High(LPARAM value) => (short)((value.Value >> 16) & 0xFFFF);
}

static class Layered
{
    public static unsafe void Show(HWND hwnd, Bitmap bitmap, float opacity)
    {
        var width = bitmap.Width;
        var height = bitmap.Height;
        var info = new BITMAPINFO();
        info.bmiHeader.biSize = (uint)sizeof(BITMAPINFOHEADER);
        info.bmiHeader.biWidth = width;
        info.bmiHeader.biHeight = -height;
        info.bmiHeader.biPlanes = 1;
        info.bmiHeader.biBitCount = 32;
        var screen = PInvoke.GetDC(HWND.Null);
        var memory = PInvoke.CreateCompatibleDC(screen);
        void* bits;
        var dib = PInvoke.CreateDIBSection(screen, &info, DIB_USAGE.DIB_RGB_COLORS, &bits, HANDLE.Null, 0);
        var old = PInvoke.SelectObject(memory, dib);
        var data = bitmap.LockBits(new Rectangle(0, 0, width, height), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        try
        {
            var source = (byte*)data.Scan0;
            var dest = (byte*)bits;
            var alpha = Math.Clamp(opacity, 0.12f, 1f);
            for (var y = 0; y < height; y++)
            {
                var row = source + y * data.Stride;
                var outRow = dest + y * width * 4;
                for (var x = 0; x < width; x++)
                {
                    var b = row[x * 4];
                    var g = row[x * 4 + 1];
                    var r = row[x * 4 + 2];
                    var a = (byte)(row[x * 4 + 3] * alpha);
                    outRow[x * 4] = (byte)(b * a / 255);
                    outRow[x * 4 + 1] = (byte)(g * a / 255);
                    outRow[x * 4 + 2] = (byte)(r * a / 255);
                    outRow[x * 4 + 3] = a;
                }
            }
        }
        finally
        {
            bitmap.UnlockBits(data);
        }

        var size = new SIZE { cx = width, cy = height };
        var blend = new BLENDFUNCTION
        {
            BlendOp = 0,
            SourceConstantAlpha = 255,
            AlphaFormat = 1,
        };
        PInvoke.GetWindowRect(hwnd, out var rect);
        PInvoke.UpdateLayeredWindow(
            hwnd, screen, new Point(rect.left, rect.top), size, memory, new Point(0, 0),
            default, blend, UPDATE_LAYERED_WINDOW_FLAGS.ULW_ALPHA);
        PInvoke.SelectObject(memory, old);
        PInvoke.DeleteObject(dib);
        PInvoke.DeleteDC(memory);
        PInvoke.ReleaseDC(HWND.Null, screen);
        PInvoke.SetWindowPos(hwnd, new HWND(-1), 0, 0, width, height, SET_WINDOW_POS_FLAGS.SWP_NOMOVE | SET_WINDOW_POS_FLAGS.SWP_NOACTIVATE);
    }
}
