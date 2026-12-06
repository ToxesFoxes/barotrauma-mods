using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
#if !HARNESS
using Barotrauma;
using Microsoft.Xna.Framework;
using Microsoft.Xna.Framework.Graphics;
#endif

namespace UIDevTools;

/// <summary>
/// Кадры игры для браузерного редактора: разовый PNG-снимок и поток по WebSocket.
/// Кадр читается с видеокарты в главном потоке (перед курсором), всё остальное -
/// уменьшение, сравнение плиток, отправка - в фоновых потоках.
/// </summary>
public static class Frames
{
    private sealed class Request
    {
        public byte[]? Target;   // куда положить кадр (переиспользуемый буфер потока), иначе новый массив
        public readonly TaskCompletionSource<(byte[] Rgba, int W, int H)> Tcs = new(TaskCreationOptions.RunContinuationsAsynchronously);
    }

    private static readonly List<Request> pending = new();
    private static readonly object pendingLock = new();
    private static int framesWaiting;
    public static double LastReadMs { get; private set; }

    // ------------------------------------------------------------------ захват (главный поток)

    private static bool HasPending { get { lock (pendingLock) { return pending.Count > 0; } } }

    private static void Capture()
    {
        Request[] reqs;
        lock (pendingLock) { reqs = pending.ToArray(); pending.Clear(); }
        framesWaiting = 0;
        if (reqs.Length == 0) { return; }
        try
        {
            if (TestSource != null) { ServeTest(reqs); return; }
#if !HARNESS
            ReadGpu(reqs);
#endif
        }
        catch (Exception e) { foreach (var r in reqs) { r.Tcs.TrySetException(e); } }
    }

#if !HARNESS
    /// <summary>Префикс GUI.DrawCursor: интерфейс нарисован, курсора и подсветки инспектора ещё нет.</summary>
    public static void CaptureInGui(SpriteBatch sb)
    {
        bool frames = HasPending, elements = HasElementPending;
        if (!frames && !elements) { return; }
        sb.End();
        try
        {
            if (frames) { Capture(); }          // сначала кадр: после смены RenderTarget задний буфер не трогаем
            if (elements) { RenderElements(sb); }
        }
        finally { sb.Begin(SpriteSortMode.Deferred, null, GUI.SamplerState, null, GameMain.ScissorTestEnable); }
    }

    // ------------------------------------------------------------------ PNG одного элемента

    private sealed class ElementRequest
    {
        public GUIComponent C = null!;
        public int Margin;
        public readonly TaskCompletionSource<byte[]> Tcs = new(TaskCreationOptions.RunContinuationsAsynchronously);
    }
    private static readonly List<ElementRequest> elementPending = new();
    private static bool HasElementPending { get { lock (pendingLock) { return elementPending.Count > 0; } } }

    /// <summary>Смешивание для прозрачного фона: цвет копится домноженным на альфу, альфа - как «поверх».</summary>
    private static readonly BlendState premulOver = new()
    {
        ColorSourceBlend = Blend.SourceAlpha, ColorDestinationBlend = Blend.InverseSourceAlpha,
        AlphaSourceBlend = Blend.One, AlphaDestinationBlend = Blend.InverseSourceAlpha
    };

    /// <summary>
    /// PNG элемента с детьми на прозрачном фоне. Приём из BaroUiPreview (lurmou, MIT,
    /// github.com/lurmou/BaroUiPreview, BaroUiHost.RenderPanelToPng): RenderTarget2D,
    /// DrawManually(alsoChildren, recursive), вырезка по Rect с отступом. Здесь фон прозрачный.
    /// Можно вызывать из любого потока: рисование выполнит поток отрисовки игры.
    /// </summary>
    public static byte[] ElementPng(GUIComponent c, int margin, int timeoutMs = 3000)
    {
        var r = new ElementRequest { C = c, Margin = Math.Clamp(margin, 0, 256) };
        lock (pendingLock) { elementPending.Add(r); }
        if (!r.Tcs.Task.Wait(timeoutMs))
        {
            lock (pendingLock) { elementPending.Remove(r); }
            throw new TimeoutException("no frame drawn (game minimized or loading?)");
        }
        return r.Tcs.Task.Result;
    }

    /// <summary>То же без ожидания: результат придёт в callback (для панели в игре, которая сама в главном потоке).</summary>
    public static void ElementPngAsync(GUIComponent c, int margin, Action<byte[]?, Exception?> done)
    {
        var r = new ElementRequest { C = c, Margin = Math.Clamp(margin, 0, 256) };
        r.Tcs.Task.ContinueWith(t => done(t.IsCompletedSuccessfully ? t.Result : null, t.Exception?.InnerException));
        lock (pendingLock) { elementPending.Add(r); }
    }

    private static void RenderElements(SpriteBatch sb)
    {
        ElementRequest[] reqs;
        lock (pendingLock) { reqs = elementPending.ToArray(); elementPending.Clear(); }
        var gd = GameMain.Instance.GraphicsDevice;
        int w = gd.PresentationParameters.BackBufferWidth, h = gd.PresentationParameters.BackBufferHeight;
        var oldScissor = gd.ScissorRectangle;
        foreach (var req in reqs)
        {
            try
            {
                using var rt = new RenderTarget2D(gd, w, h, false, SurfaceFormat.Color, DepthFormat.None);
                gd.SetRenderTarget(rt);
                gd.ScissorRectangle = new Rectangle(0, 0, w, h);
                gd.Clear(Color.Transparent);
                sb.Begin(SpriteSortMode.Deferred, premulOver, GUI.SamplerState, null, GameMain.ScissorTestEnable);
                req.C.DrawManually(sb, alsoChildren: true, recursive: true);
                sb.End();
                gd.SetRenderTarget(null);

                Rectangle crop = req.C.Rect;
                int x0 = Math.Clamp(crop.X - req.Margin, 0, w - 1), y0 = Math.Clamp(crop.Y - req.Margin, 0, h - 1);
                int x1 = Math.Clamp(crop.Right + req.Margin, x0 + 1, w), y1 = Math.Clamp(crop.Bottom + req.Margin, y0 + 1, h);
                int cw = x1 - x0, ch = y1 - y0;
                var data = new Color[cw * ch];
                rt.GetData(0, new Rectangle(x0, y0, cw, ch), data, 0, data.Length);
                var bytes = MemoryMarshal.AsBytes(data.AsSpan()).ToArray();
                // цвет накоплен домноженным на альфу - для PNG возвращаем обычный
                for (int i = 0; i < bytes.Length; i += 4)
                {
                    int a = bytes[i + 3];
                    if (a == 0) { bytes[i] = bytes[i + 1] = bytes[i + 2] = 0; continue; }
                    if (a == 255) { continue; }
                    bytes[i] = (byte)Math.Min(255, bytes[i] * 255 / a);
                    bytes[i + 1] = (byte)Math.Min(255, bytes[i + 1] * 255 / a);
                    bytes[i + 2] = (byte)Math.Min(255, bytes[i + 2] * 255 / a);
                }
                req.Tcs.SetResult(UIDevTools.Png.Encode(bytes, cw, ch, 1, keepAlpha: true));
            }
            catch (Exception e)
            {
                try { gd.SetRenderTarget(null); } catch { }
                try { sb.End(); } catch { }
                req.Tcs.TrySetException(e);
            }
        }
        gd.ScissorRectangle = oldScissor;
    }

    /// <summary>Постфикс GameMain.Draw: запасной путь, если интерфейс не рисуется (DisableHUD и т.п.).</summary>
    public static void AfterGameDraw()
    {
        if (!HasPending) { framesWaiting = 0; return; }
        if (++framesWaiting < 3) { return; }
        Capture();
    }

    private static Color[]? readBuf;           // один буфер чтения на разрешение

    private static void ReadGpu(Request[] reqs)
    {
        var sw = Stopwatch.StartNew();
        var gd = GameMain.Instance.GraphicsDevice;
        int w = gd.PresentationParameters.BackBufferWidth, h = gd.PresentationParameters.BackBufferHeight;
        if (readBuf == null || readBuf.Length != w * h) { readBuf = new Color[w * h]; }
        gd.GetBackBufferData(readBuf);
        var src = MemoryMarshal.AsBytes(readBuf.AsSpan());
        foreach (var r in reqs)
        {
            var dst = r.Target != null && r.Target.Length == src.Length ? r.Target : new byte[src.Length];
            src.CopyTo(dst);
            r.Tcs.SetResult((dst, w, h));
        }
        LastReadMs = sw.Elapsed.TotalMilliseconds;
    }
#endif

    // ------------------------------------------------------------------ проверка без игры

    /// <summary>Только для тестового стенда: источник кадров вместо видеокарты.</summary>
    public static Func<(byte[] Rgba, int W, int H)>? TestSource;

    /// <summary>Только для тестового стенда: «кадр нарисован».</summary>
    public static void TestPump() { if (HasPending) { Capture(); } }

    private static void ServeTest(Request[] reqs)
    {
        var (rgba, w, h) = TestSource!();
        foreach (var r in reqs)
        {
            var dst = r.Target != null && r.Target.Length == rgba.Length ? r.Target : new byte[rgba.Length];
            rgba.CopyTo(dst, 0);
            r.Tcs.SetResult((dst, w, h));
        }
    }

    private static (byte[] Rgba, int W, int H) RequestFrame(byte[]? target, int timeoutMs = 3000)
    {
        var r = new Request { Target = target };
        lock (pendingLock) { pending.Add(r); }
        if (!r.Tcs.Task.Wait(timeoutMs))
        {
            lock (pendingLock) { pending.Remove(r); }
            throw new TimeoutException("no frame drawn (game minimized or loading?)");
        }
        return r.Tcs.Task.Result;
    }

    // ------------------------------------------------------------------ PNG

    public static byte[] Png(int step)
    {
        var (rgba, w, h) = RequestFrame(null);
        return UIDevTools.Png.Encode(rgba, w, h, step);
    }

    // ------------------------------------------------------------------ поток по WebSocket

    private const int Tile = 32;
    private static int streams;
    public static int ActiveStreams => Volatile.Read(ref streams);

    public static bool IsUpgrade(Dictionary<string, string> headers) =>
        headers.TryGetValue("upgrade", out var u) && u.Equals("websocket", StringComparison.OrdinalIgnoreCase);

    /// <summary>
    /// Держит соединение и шлёт кадры, пока браузер не закроет его.
    /// Сообщение: "UIDF", u16 ширина, u16 высота, u16 размер плитки, u16 число плиток, u32 номер кадра,
    /// затем плитки: u16 tx, u16 ty и пиксели RGBA построчно (крайние плитки меньше).
    /// </summary>
    public static void RunStream(NetworkStream s, Dictionary<string, string> headers, Dictionary<string, string> q)
    {
        string key = headers.TryGetValue("sec-websocket-key", out var k) ? k : "";
        string accept = Convert.ToBase64String(SHA1.HashData(Encoding.ASCII.GetBytes(key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")));
        var resp = Encoding.ASCII.GetBytes("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" +
                                           $"Sec-WebSocket-Accept: {accept}\r\n\r\n");
        s.Write(resp, 0, resp.Length);

        int step = q.TryGetValue("step", out var st) && int.TryParse(st, out var sv) ? Math.Clamp(sv, 1, 4) : 2;
        int fps = q.TryGetValue("fps", out var fs) && int.TryParse(fs, out var fv) ? Math.Clamp(fv, 1, 60) : 30;

        Interlocked.Increment(ref streams);
        var closed = new CancellationTokenSource();
        var reader = new Thread(() => ReadClient(s, closed)) { IsBackground = true, Name = "UIDevTools.ws.read" };
        reader.Start();
        try
        {
            byte[]? bufA = null, bufB = null;   // полный кадр с GPU, по очереди
            byte[]? prev = null, cur = null;     // уменьшенные кадры для сравнения
            int pw = 0, ph = 0;
            uint frameNo = 0;
            var interval = TimeSpan.FromMilliseconds(1000.0 / fps);
            var sw = new Stopwatch();
            var msg = new List<byte>(1 << 16);
            while (!closed.IsCancellationRequested)
            {
                sw.Restart();
                (byte[] full, int w, int h) frame;
                try { frame = RequestFrame(bufA, 2000); }
                catch (TimeoutException) { continue; }
                (bufA, bufB) = (bufB, frame.full);

                int dw = frame.w / step, dh = frame.h / step;
                if (dw != pw || dh != ph) { prev = null; cur = null; pw = dw; ph = dh; }
                cur ??= new byte[dw * dh * 4];
                Downscale(frame.full, frame.w, frame.h, step, cur, dw, dh);

                BuildMessage(msg, cur, prev, dw, dh, ++frameNo);
                if (msg.Count > 16) { SendBinary(s, msg); }
                (prev, cur) = (cur, prev);

                var left = interval - sw.Elapsed;
                // не чаще, чем позволяет чтение кадра: держим игру не загруженной больше чем на ~25%
                var minGap = TimeSpan.FromMilliseconds(LastReadMs * 3);
                if (minGap > left) { left = minGap; }
                if (left > TimeSpan.Zero) { closed.Token.WaitHandle.WaitOne(left); }
            }
        }
        catch (Exception) { /* браузер ушёл */ }
        finally
        {
            closed.Cancel();
            Interlocked.Decrement(ref streams);
        }
    }

    private static void Downscale(byte[] src, int w, int h, int step, byte[] dst, int dw, int dh)
    {
        // берём каждый step-й пиксель; альфу ставим 255 (в буфере кадра она бывает нулевой)
        int d = 0;
        for (int y = 0; y < dh; y++)
        {
            int row = (y * step) * w * 4;
            for (int x = 0; x < dw; x++)
            {
                int i = row + x * step * 4;
                dst[d] = src[i]; dst[d + 1] = src[i + 1]; dst[d + 2] = src[i + 2]; dst[d + 3] = 255;
                d += 4;
            }
        }
    }

    private static void BuildMessage(List<byte> msg, byte[] cur, byte[]? prev, int w, int h, uint frameNo)
    {
        msg.Clear();
        msg.AddRange("UIDF"u8.ToArray());
        U16(msg, w); U16(msg, h); U16(msg, Tile);
        int countPos = msg.Count; U16(msg, 0);
        U32(msg, frameNo);
        int count = 0;
        int tilesX = (w + Tile - 1) / Tile, tilesY = (h + Tile - 1) / Tile;
        for (int ty = 0; ty < tilesY; ty++)
        {
            for (int tx = 0; tx < tilesX; tx++)
            {
                int x0 = tx * Tile, y0 = ty * Tile;
                int tw = Math.Min(Tile, w - x0), th = Math.Min(Tile, h - y0);
                if (prev != null && !Changed(cur, prev, w, x0, y0, tw, th)) { continue; }
                U16(msg, tx); U16(msg, ty);
                for (int y = 0; y < th; y++)
                {
                    int off = ((y0 + y) * w + x0) * 4;
                    msg.AddRange(new ArraySegment<byte>(cur, off, tw * 4));
                }
                count++;
            }
        }
        if (count == 0) { msg.Clear(); return; }
        msg[countPos] = (byte)(count & 0xFF);
        msg[countPos + 1] = (byte)(count >> 8);
    }

    private static bool Changed(byte[] a, byte[] b, int w, int x0, int y0, int tw, int th)
    {
        for (int y = 0; y < th; y++)
        {
            int off = ((y0 + y) * w + x0) * 4;
            if (!a.AsSpan(off, tw * 4).SequenceEqual(b.AsSpan(off, tw * 4))) { return true; }
        }
        return false;
    }

    private static void U16(List<byte> l, int v) { l.Add((byte)(v & 0xFF)); l.Add((byte)((v >> 8) & 0xFF)); }
    private static void U32(List<byte> l, uint v) { l.Add((byte)v); l.Add((byte)(v >> 8)); l.Add((byte)(v >> 16)); l.Add((byte)(v >> 24)); }

    private static byte[] sendBuf = new byte[1 << 20];

    private static void SendBinary(NetworkStream s, List<byte> payload)
    {
        int n = payload.Count;
        int head = n < 126 ? 2 : n <= 0xFFFF ? 4 : 10;
        if (sendBuf.Length < n + head) { sendBuf = new byte[(n + head) * 2]; }
        sendBuf[0] = 0x82; // FIN + binary
        if (head == 2) { sendBuf[1] = (byte)n; }
        else if (head == 4) { sendBuf[1] = 126; sendBuf[2] = (byte)(n >> 8); sendBuf[3] = (byte)n; }
        else
        {
            sendBuf[1] = 127;
            ulong L = (ulong)n;
            for (int i = 0; i < 8; i++) { sendBuf[2 + i] = (byte)(L >> (56 - 8 * i)); }
        }
        payload.CopyTo(sendBuf, head);
        s.Write(sendBuf, 0, n + head);
    }

    /// <summary>Читаем кадры от браузера только чтобы заметить закрытие (и ответить на ping).</summary>
    private static void ReadClient(NetworkStream s, CancellationTokenSource closed)
    {
        try
        {
            var hdr = new byte[14];
            while (!closed.IsCancellationRequested)
            {
                if (!ReadExact(s, hdr, 0, 2)) { break; }
                int op = hdr[0] & 0x0F;
                bool masked = (hdr[1] & 0x80) != 0;
                long len = hdr[1] & 0x7F;
                if (len == 126) { if (!ReadExact(s, hdr, 2, 2)) { break; } len = (hdr[2] << 8) | hdr[3]; }
                else if (len == 127) { if (!ReadExact(s, hdr, 2, 8)) { break; } len = 0; for (int i = 0; i < 8; i++) { len = (len << 8) | hdr[2 + i]; } }
                if (masked && !ReadExact(s, hdr, 10, 4)) { break; }
                var data = new byte[Math.Min(len, 1 << 16)];
                long left = len;
                while (left > 0) { int r = s.Read(data, 0, (int)Math.Min(left, data.Length)); if (r <= 0) { left = -1; break; } left -= r; }
                if (left < 0 || op == 0x8) { break; } // close
            }
        }
        catch { }
        finally { closed.Cancel(); }
    }

    private static bool ReadExact(NetworkStream s, byte[] buf, int off, int n)
    {
        while (n > 0) { int r = s.Read(buf, off, n); if (r <= 0) { return false; } off += r; n -= r; }
        return true;
    }
}
