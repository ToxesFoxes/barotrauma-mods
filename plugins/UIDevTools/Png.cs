using System;
using System.IO;
using System.IO.Compression;

namespace UIDevTools;

/// <summary>Минимальный PNG-кодировщик (RGBA, фильтр None/Sub) - без System.Drawing.</summary>
public static class Png
{
    private static readonly uint[] crcTable = MakeCrcTable();

    /// <param name="rgba">пиксели построчно сверху вниз, 4 байта на пиксель</param>
    /// <param name="step">1 - полный размер, 2 - каждый второй пиксель</param>
    public static byte[] Encode(byte[] rgba, int width, int height, int step = 1, bool keepAlpha = false)
    {
        int w = width / step, h = height / step;
        using var ms = new MemoryStream();
        ms.Write(new byte[] { 137, 80, 78, 71, 13, 10, 26, 10 });

        var ihdr = new byte[13];
        WriteBE(ihdr, 0, (uint)w);
        WriteBE(ihdr, 4, (uint)h);
        ihdr[8] = 8;  // бит на канал
        ihdr[9] = 6;  // RGBA
        Chunk(ms, "IHDR", ihdr);

        using (var raw = new MemoryStream())
        {
            using (var z = new ZLibStream(raw, CompressionLevel.Fastest, leaveOpen: true))
            {
                var line = new byte[1 + w * 4];
                for (int y = 0; y < h; y++)
                {
                    line[0] = 1; // Sub: соседние пиксели похожи, сжимается лучше
                    int src = (y * step) * width * 4;
                    int prevR = 0, prevG = 0, prevB = 0, prevA = 0;
                    for (int x = 0; x < w; x++)
                    {
                        int s = src + x * step * 4, d = 1 + x * 4;
                        byte r = rgba[s], g = rgba[s + 1], b = rgba[s + 2], a = keepAlpha ? rgba[s + 3] : (byte)255;
                        line[d] = (byte)(r - prevR);
                        line[d + 1] = (byte)(g - prevG);
                        line[d + 2] = (byte)(b - prevB);
                        line[d + 3] = (byte)(a - prevA);
                        prevR = r; prevG = g; prevB = b; prevA = a;
                    }
                    z.Write(line, 0, line.Length);
                }
            }
            Chunk(ms, "IDAT", raw.ToArray());
        }
        Chunk(ms, "IEND", Array.Empty<byte>());
        return ms.ToArray();
    }

    private static void Chunk(Stream s, string type, byte[] data)
    {
        var len = new byte[4];
        WriteBE(len, 0, (uint)data.Length);
        s.Write(len);
        var t = System.Text.Encoding.ASCII.GetBytes(type);
        s.Write(t);
        s.Write(data);
        uint crc = 0xFFFFFFFF;
        crc = Crc(crc, t);
        crc = Crc(crc, data);
        var c = new byte[4];
        WriteBE(c, 0, crc ^ 0xFFFFFFFF);
        s.Write(c);
    }

    private static void WriteBE(byte[] b, int o, uint v)
    {
        b[o] = (byte)(v >> 24); b[o + 1] = (byte)(v >> 16); b[o + 2] = (byte)(v >> 8); b[o + 3] = (byte)v;
    }

    private static uint Crc(uint crc, byte[] data)
    {
        foreach (byte b in data) { crc = crcTable[(crc ^ b) & 0xFF] ^ (crc >> 8); }
        return crc;
    }

    private static uint[] MakeCrcTable()
    {
        var t = new uint[256];
        for (uint n = 0; n < 256; n++)
        {
            uint c = n;
            for (int k = 0; k < 8; k++) { c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1; }
            t[n] = c;
        }
        return t;
    }
}
