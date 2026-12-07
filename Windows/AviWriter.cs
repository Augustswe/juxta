namespace Tietu;

/// <summary>把 JPEG 帧写成 Windows 能直接打开的 MJPEG AVI。</summary>
sealed class AviWriter : IDisposable
{
    readonly FileStream stream;
    readonly BinaryWriter writer;
    readonly int width;
    readonly int height;
    readonly int fps;
    readonly List<int> sizes = new();
    bool closed;

    public AviWriter(string path, int width, int height, int fps)
    {
        this.width = width;
        this.height = height;
        this.fps = Math.Max(1, fps);
        stream = File.Create(path);
        writer = new BinaryWriter(stream);
        WriteHeader(0);
    }

    public void AddJpeg(byte[] jpeg)
    {
        if (closed) return;
        var size = jpeg.Length + (jpeg.Length & 1);
        writer.Write(new[] { (byte)'0', (byte)'0', (byte)'d', (byte)'c' });
        writer.Write(size);
        writer.Write(jpeg);
        if ((jpeg.Length & 1) == 1) writer.Write((byte)0);
        sizes.Add(size);
    }

    public void Dispose()
    {
        if (closed) return;
        closed = true;
        writer.Flush();
        stream.Position = 0;
        WriteHeader(sizes.Count);
        writer.Flush();
        stream.Dispose();
    }

    void WriteHeader(int frames)
    {
        var moviSize = 4;
        foreach (var size in sizes) moviSize += 8 + size;
        var indexSize = sizes.Count * 16;
        var riffSize = 4 + (4 + 4 + HeaderListSize()) + (8 + moviSize) + (8 + indexSize);

        void Four(string s)
        {
            writer.Write((byte)s[0]);
            writer.Write((byte)s[1]);
            writer.Write((byte)s[2]);
            writer.Write((byte)s[3]);
        }

        Four("RIFF");
        writer.Write(riffSize);
        Four("AVI ");
        Four("LIST");
        writer.Write(HeaderListSize());
        Four("hdrl");
        Four("avih");
        writer.Write(56);
        writer.Write(1_000_000 / fps);
        writer.Write(width * height * 3);
        writer.Write(0);
        writer.Write(0x10);
        writer.Write(frames);
        writer.Write(0);
        writer.Write(1);
        writer.Write(0);
        writer.Write(width);
        writer.Write(height);
        writer.Write(0);
        writer.Write(0);
        writer.Write(0);
        writer.Write(0);

        Four("LIST");
        writer.Write(4 + 8 + 56 + 8 + 40);
        Four("strl");
        Four("strh");
        writer.Write(56);
        Four("vids");
        Four("MJPG");
        writer.Write(0);
        writer.Write(0);
        writer.Write(0);
        writer.Write(1);
        writer.Write(fps);
        writer.Write(0);
        writer.Write(frames);
        writer.Write(width * height * 3);
        writer.Write(-1);
        writer.Write(0);
        writer.Write(0);
        writer.Write((short)0);
        writer.Write((short)0);
        writer.Write((short)width);
        writer.Write((short)height);

        Four("strf");
        writer.Write(40);
        writer.Write(40);
        writer.Write(width);
        writer.Write(height);
        writer.Write((short)1);
        writer.Write((short)24);
        Four("MJPG");
        writer.Write(width * height * 3);
        writer.Write(0);
        writer.Write(0);
        writer.Write(0);
        writer.Write(0);

        Four("LIST");
        writer.Write(moviSize);
        Four("movi");
        if (frames == 0) return;

        writer.Flush();
        stream.Position = stream.Length;
        Four("idx1");
        writer.Write(indexSize);
        var offset = 4;
        foreach (var size in sizes)
        {
            Four("00dc");
            writer.Write(0x10);
            writer.Write(offset);
            writer.Write(size);
            offset += 8 + size;
        }
    }

    static int HeaderListSize() => 4 + 8 + 56 + 8 + 4 + 8 + 56 + 8 + 40;
}
