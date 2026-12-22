using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;

namespace Tietu;

sealed class Recorder
{
    readonly Rectangle screen;
    readonly AviWriter writer;
    readonly string path;

    public Recorder(Rectangle screen, string path)
    {
        this.screen = screen;
        this.path = path;
        var width = Math.Max(2, screen.Width & ~1);
        var height = Math.Max(2, screen.Height & ~1);
        writer = new AviWriter(path, width, height, 15);
    }

    public void Tick()
    {
        var width = Math.Max(2, screen.Width & ~1);
        var height = Math.Max(2, screen.Height & ~1);
        using var bitmap = new Bitmap(width, height, PixelFormat.Format24bppRgb);
        using (var graphics = Graphics.FromImage(bitmap))
        {
            graphics.CopyFromScreen(
                screen.Left, screen.Top, 0, 0,
                new Size(width, height),
                CopyPixelOperation.SourceCopy);
        }
        using var jpeg = new MemoryStream();
        bitmap.Save(jpeg, ImageFormat.Jpeg);
        writer.AddJpeg(jpeg.ToArray());
    }

    public void Stop()
    {
        writer.Dispose();
        try
        {
            Process.Start(new ProcessStartInfo("explorer.exe", "/select,\"" + path + "\"") { UseShellExecute = true });
        }
        catch (System.ComponentModel.Win32Exception)
        {
        }
    }
}
