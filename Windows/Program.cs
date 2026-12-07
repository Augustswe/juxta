using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using Windows.Win32;
using Windows.Win32.Foundation;
using Windows.Win32.Graphics.Gdi;
using Windows.Win32.System.Memory;
using Windows.Win32.UI.Input.KeyboardAndMouse;
using Windows.Win32.UI.Shell;
using Windows.Win32.UI.WindowsAndMessaging;

namespace Tietu;

static class Program
{
    const uint WmHotkey = 0x0312;
    const uint WmClipboard = 0x031D;
    const uint WmUser = 0x0400;
    const uint TrayMessage = WmUser + 1;
    const uint WmLButtonDown = 0x0201;
    const uint WmLButtonUp = 0x0202;
    const uint WmRButtonUp = 0x0205;
    const uint WmMouseMove = 0x0200;
    const uint WmMouseWheel = 0x020A;
    const uint WmKeyDown = 0x0100;
    const uint WmDestroy = 0x0002;
    const uint WmPaint = 0x000F;
    const uint WmTimer = 0x0113;
    const int CfDib = 8;

    const int IdPin = 1;
    const int IdRegion = 2;
    const int IdScreen = 3;
    const int IdRecord = 4;
    const int IdPass = 5;
    const int IdOpacityDown = 6;
    const int IdOpacityUp = 7;
    const int IdHide = 8;

    static readonly WNDPROC WindowProc = OnMessage;
    static HWND messageWindow;
    static readonly List<Bitmap> history = new();
    static readonly List<PinWindow> pins = new();
    static bool hidden;
    static bool passThrough;
    static float opacity = 1f;
    static ShotOverlay? overlay;
    static Recorder? recorder;
    static HICON trayIcon;

    [STAThread]
    static void Main()
    {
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

        messageWindow = CreatePopup(WINDOW_EX_STYLE.WS_EX_TOOLWINDOW, "贴图工具", 0, 0, 0, 0, HWND.Null);
        PInvoke.AddClipboardFormatListener(messageWindow);
        InstallHotkeys();
        AddTrayIcon();
        RememberClipboard();

        while (PInvoke.GetMessage(out var msg, HWND.Null, 0, 0))
        {
            PInvoke.TranslateMessage(msg);
            PInvoke.DispatchMessage(msg);
        }
    }

    static void InstallHotkeys()
    {
        var mod = HOT_KEY_MODIFIERS.MOD_CONTROL | HOT_KEY_MODIFIERS.MOD_SHIFT | HOT_KEY_MODIFIERS.MOD_NOREPEAT;
        PInvoke.RegisterHotKey(messageWindow, IdPin, mod, (uint)'V');
        PInvoke.RegisterHotKey(messageWindow, IdRegion, mod, (uint)'A');
        PInvoke.RegisterHotKey(messageWindow, IdScreen, mod, (uint)'3');
        PInvoke.RegisterHotKey(messageWindow, IdRecord, mod, (uint)'R');
        PInvoke.RegisterHotKey(messageWindow, IdPass, mod, (uint)'T');
        PInvoke.RegisterHotKey(messageWindow, IdOpacityDown, mod, 0xDB);
        PInvoke.RegisterHotKey(messageWindow, IdOpacityUp, mod, 0xDD);
        PInvoke.RegisterHotKey(messageWindow, IdHide, mod, 0xDC);
    }

    static unsafe LRESULT OnMessage(HWND hwnd, uint msg, WPARAM wParam, LPARAM lParam)
    {
        if (hwnd == messageWindow || hwnd == HWND.Null)
        {
            if (msg == WmHotkey) OnHotkey((int)wParam.Value);
            else if (msg == WmClipboard) RememberClipboard();
            else if (msg == TrayMessage && lParam.Value == WmRButtonUp) ShowTrayMenu();
            else if (msg == WmTimer && recorder != null) recorder.Tick();
            else if (msg == WmDestroy) PInvoke.PostQuitMessage(0);
        }

        var pin = pins.FirstOrDefault(p => p.Handle == hwnd);
        if (pin != null) return pin.HandleMessage(msg, wParam, lParam);
        if (overlay != null && overlay.Handle == hwnd) return overlay.HandleMessage(msg, wParam, lParam);
        return PInvoke.DefWindowProc(hwnd, msg, wParam, lParam);
    }

    static void OnHotkey(int id)
    {
        switch (id)
        {
            case IdPin:
                if (CaretIsVisible()) PasteLatest();
                else PinLatest();
                break;
            case IdRegion:
                overlay ??= new ShotOverlay(messageWindow, bitmap => Remember(bitmap, "框选截图", pin: true));
                break;
            case IdScreen:
                CaptureScreen();
                break;
            case IdRecord:
                ToggleRecord();
                break;
            case IdPass:
                passThrough = !passThrough;
                foreach (var pin in pins) pin.SetPassThrough(passThrough);
                break;
            case IdOpacityDown:
                SetOpacity(opacity - 0.1f);
                break;
            case IdOpacityUp:
                SetOpacity(opacity + 0.1f);
                break;
            case IdHide:
                hidden = !hidden;
                foreach (var pin in pins) pin.SetHidden(hidden);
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
        OpenPin(history[0]);
    }

    static void PasteLatest()
    {
        RememberClipboard();
        if (history.Count == 0) return;
        PutOnClipboard(history[0]);
        SendCtrlV();
    }

    static void CaptureScreen()
    {
        if (!PInvoke.GetCursorPos(out var point)) return;
        var monitor = PInvoke.MonitorFromPoint(point, MONITOR_FROM_FLAGS.MONITOR_DEFAULTTONEAREST);
        var info = new MONITORINFO { cbSize = (uint)Marshal.SizeOf<MONITORINFO>() };
        if (!PInvoke.GetMonitorInfo(monitor, ref info)) return;
        var rect = info.rcMonitor;
        var width = rect.right - rect.left;
        var height = rect.bottom - rect.top;
        using var bitmap = new Bitmap(width, height, PixelFormat.Format32bppArgb);
        using (var graphics = Graphics.FromImage(bitmap))
        {
            graphics.CopyFromScreen(rect.left, rect.top, 0, 0, new Size(width, height), CopyPixelOperation.SourceCopy);
        }
        var copy = (Bitmap)bitmap.Clone();
        var folder = MediaFolder(pictures: true);
        copy.Save(Path.Combine(folder, $"截图 {DateTime.Now:yyyy-MM-dd HH-mm-ss}.png"), ImageFormat.Png);
        Remember(copy, "整个屏幕", pin: true);
    }

    static void ToggleRecord()
    {
        if (recorder != null)
        {
            PInvoke.KillTimer(messageWindow, 1);
            recorder.Stop();
            recorder = null;
            return;
        }
        if (!PInvoke.GetCursorPos(out var point)) return;
        var monitor = PInvoke.MonitorFromPoint(point, MONITOR_FROM_FLAGS.MONITOR_DEFAULTTONEAREST);
        var info = new MONITORINFO { cbSize = (uint)Marshal.SizeOf<MONITORINFO>() };
        if (!PInvoke.GetMonitorInfo(monitor, ref info)) return;
        var path = Path.Combine(MediaFolder(pictures: false), $"录屏 {DateTime.Now:yyyy-MM-dd HH-mm-ss}.avi");
        recorder = new Recorder(info.rcMonitor, path);
        PInvoke.SetTimer(messageWindow, 1, 125, null);
    }

    static uint clipboardSequence;

    static void RememberClipboard()
    {
        var sequence = PInvoke.GetClipboardSequenceNumber();
        if (sequence == clipboardSequence) return;
        clipboardSequence = sequence;
        var image = ReadClipboard();
        if (image != null) Remember(image, "剪贴板", pin: false);
    }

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

    static void Remember(Bitmap bitmap, string title, bool pin)
    {
        _ = title;
        history.Insert(0, bitmap);
        while (history.Count > 8)
        {
            history[^1].Dispose();
            history.RemoveAt(history.Count - 1);
        }
        if (pin) OpenPin(bitmap);
    }

    static void OpenPin(Bitmap bitmap)
    {
        var window = new PinWindow((Bitmap)bitmap.Clone(), opacity, passThrough);
        pins.Add(window);
        window.Closed += () => pins.Remove(window);
    }

    public static void Forget(PinWindow window) => pins.Remove(window);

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

    static void SendCtrlV()
    {
        INPUT[] inputs =
        [
            Key(VIRTUAL_KEY.VK_CONTROL, false),
            Key((VIRTUAL_KEY)'V', false),
            Key((VIRTUAL_KEY)'V', true),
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

    static string MediaFolder(bool pictures)
    {
        var root = Environment.GetFolderPath(pictures
            ? Environment.SpecialFolder.MyPictures
            : Environment.SpecialFolder.MyVideos);
        var folder = Path.Combine(root, "贴图工具");
        Directory.CreateDirectory(folder);
        return folder;
    }

    static void AddTrayIcon()
    {
        using var bitmap = new Bitmap(32, 32);
        using (var g = Graphics.FromImage(bitmap))
        {
            g.Clear(Color.Teal);
            g.FillEllipse(Brushes.OrangeRed, 10, 4, 12, 12);
        }
        trayIcon = (HICON)bitmap.GetHicon();
        var data = new NOTIFYICONDATAW
        {
            cbSize = (uint)Marshal.SizeOf<NOTIFYICONDATAW>(),
            hWnd = messageWindow,
            uID = 1,
            uFlags = NOTIFY_ICON_DATA_FLAGS.NIF_MESSAGE | NOTIFY_ICON_DATA_FLAGS.NIF_ICON | NOTIFY_ICON_DATA_FLAGS.NIF_TIP,
            uCallbackMessage = TrayMessage,
            hIcon = trayIcon,
            szTip = "贴图工具",
        };
        PInvoke.Shell_NotifyIcon(NOTIFY_ICON_MESSAGE.NIM_ADD, data);
    }

    static unsafe void ShowTrayMenu()
    {
        var menu = PInvoke.CreatePopupMenu();
        AddMenuItem(menu, MENU_ITEM_FLAGS.MF_STRING, 1, "贴上最近的图片\tCtrl+Shift+V");
        AddMenuItem(menu, MENU_ITEM_FLAGS.MF_STRING, 2, "框选截图并贴上\tCtrl+Shift+A");
        AddMenuItem(menu, MENU_ITEM_FLAGS.MF_STRING, 3, "截取整个屏幕并贴上\tCtrl+Shift+3");
        AddMenuItem(menu, MENU_ITEM_FLAGS.MF_STRING, 4, recorder == null ? "开始录制屏幕\tCtrl+Shift+R" : "停止录制屏幕\tCtrl+Shift+R");
        AddMenuItem(menu, MENU_ITEM_FLAGS.MF_SEPARATOR, 0, null);
        AddMenuItem(menu, MENU_ITEM_FLAGS.MF_STRING, 9, "退出");
        PInvoke.GetCursorPos(out var point);
        PInvoke.SetForegroundWindow(messageWindow);
        int command = PInvoke.TrackPopupMenuEx(menu, 0x0100, point.X, point.Y, messageWindow, null);
        PInvoke.DestroyMenu(menu);
        switch (command)
        {
            case 1: PinLatest(); break;
            case 2: OnHotkey(IdRegion); break;
            case 3: CaptureScreen(); break;
            case 4: ToggleRecord(); break;
            case 9:
                PInvoke.Shell_NotifyIcon(NOTIFY_ICON_MESSAGE.NIM_DELETE, new NOTIFYICONDATAW
                {
                    cbSize = (uint)Marshal.SizeOf<NOTIFYICONDATAW>(),
                    hWnd = messageWindow,
                    uID = 1,
                });
                PInvoke.PostQuitMessage(0);
                break;
        }
    }

    public static void OverlayClosed() => overlay = null;

    internal static unsafe HWND CreatePopup(WINDOW_EX_STYLE ex, string title, int x, int y, int w, int h, HWND parent)
    {
        fixed (char* cls = "TietuWindow")
        fixed (char* text = title)
        {
            return PInvoke.CreateWindowEx(
                ex, cls, text, WINDOW_STYLE.WS_POPUP,
                x, y, w, h, parent, HMENU.Null,
                PInvoke.GetModuleHandle(default(PCWSTR)), null);
        }
    }

    static unsafe void AddMenuItem(HMENU menu, MENU_ITEM_FLAGS flags, nuint id, string? label)
    {
        if (label == null)
        {
            PInvoke.AppendMenu(menu, flags, id, default(PCWSTR));
            return;
        }
        fixed (char* text = label)
        {
            PInvoke.AppendMenu(menu, flags, id, text);
        }
    }
}

sealed class PinWindow
{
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

    public void SetOpacity(float value)
    {
        opacity = value;
        Present();
    }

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

    public LRESULT HandleMessage(uint msg, WPARAM wParam, LPARAM lParam)
    {
        switch (msg)
        {
            case 0x0201:
                dragging = true;
                dragX = Low(lParam);
                dragY = High(lParam);
                PInvoke.GetWindowRect(Handle, out var start);
                originX = start.left;
                originY = start.top;
                PInvoke.SetCapture(Handle);
                PInvoke.SetFocus(Handle);
                return default;
            case 0x0200 when dragging:
                var dx = Low(lParam) - dragX;
                var dy = High(lParam) - dragY;
                PInvoke.SetWindowPos(Handle, HWND.Null, originX + dx, originY + dy, 0, 0, SET_WINDOW_POS_FLAGS.SWP_NOSIZE | SET_WINDOW_POS_FLAGS.SWP_NOZORDER);
                return default;
            case 0x0202:
                dragging = false;
                PInvoke.ReleaseCapture();
                return default;
            case 0x020A:
                if ((wParam.Value & 0x0008) != 0)
                {
                    var delta = (short)((wParam.Value >> 16) & 0xFFFF);
                    zoom = Math.Clamp(zoom * (delta > 0 ? 1.1f : 1f / 1.1f), 0.1f, 8f);
                    Present();
                }
                return default;
            case 0x0100:
                OnKey((int)wParam.Value);
                return default;
            case 0x0002:
                source.Dispose();
                Closed?.Invoke();
                return default;
        }
        return PInvoke.DefWindowProc(Handle, msg, wParam, lParam);
    }

    void OnKey(int key)
    {
        if (key == 0x1B)
        {
            PInvoke.DestroyWindow(Handle);
            return;
        }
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
            g.InterpolationMode = System.Drawing.Drawing2D.InterpolationMode.HighQualityBicubic;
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
