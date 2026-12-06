using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Sockets;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using Barotrauma;
using Microsoft.Xna.Framework;

namespace UIDevTools;

/// <summary>
/// Локальный HTTP-сервер для браузерного редактора (только 127.0.0.1).
/// Сеть - в фоновых потоках, всё, что трогает интерфейс игры, - в главном потоке через очередь.
/// editor.html читается с диска при каждом запросе, так что редактор правится без перезапуска игры.
/// </summary>
public static class Server
{
    public const int BasePort = 7878;
    public static int Port { get; private set; }
    /// <summary>"game" - плагин в игре, "standalone" - отдельный редактор без игры.</summary>
    public static string Mode = "game";
    /// <summary>Standalone: сменить разрешение холста (ширина, высота). В игре не задано.</summary>
    public static Action<int, int>? ResizeCanvas;
    public static string Url => $"http://127.0.0.1:{Port}/";

    private static TcpListener? listener;
    private static Thread? acceptThread;
    private static volatile bool running;
    private static string? modDir;

    private static readonly ConcurrentQueue<Action> mainQueue = new();

    // ------------------------------------------------------------------ id элементов на время сессии

    private static readonly ConditionalWeakTable<GUIComponent, object> ids = new();
    private static readonly Dictionary<int, WeakReference<GUIComponent>> byId = new();
    private static int nextId = 1;

    public static int IdOf(GUIComponent c)
    {
        if (ids.TryGetValue(c, out var o)) { return (int)o; }
        int id = nextId++;
        ids.Add(c, id);
        byId[id] = new WeakReference<GUIComponent>(c);
        return id;
    }

    public static GUIComponent? ById(int id) =>
        byId.TryGetValue(id, out var w) && w.TryGetTarget(out var c) ? c : null;

    // ------------------------------------------------------------------ запуск

    public static void Start(string? dir)
    {
        modDir = dir;
        for (int p = BasePort; p < BasePort + 8; p++)
        {
            try
            {
                listener = new TcpListener(IPAddress.Loopback, p);
                listener.Start();
                Port = p;
                break;
            }
            catch (SocketException) { listener = null; }
        }
        if (listener == null) { Plugin.Log("[UIDevTools] web editor: no free port", true); return; }
        running = true;
        acceptThread = new Thread(AcceptLoop) { IsBackground = true, Name = "UIDevTools.Server" };
        acceptThread.Start();
    }

    public static void Stop()
    {
        running = false;
        try { listener?.Stop(); } catch { }
        listener = null;
    }

    /// <summary>Вызывается из главного потока каждый кадр (постфикс GUI.Update).</summary>
    /// <summary>Выполнить действие в главном потоке на ближайшем кадре.</summary>
    public static void Post(Action a) => mainQueue.Enqueue(a);

    public static void PumpMainThread()
    {
        int n = 0;
        while (n++ < 50 && mainQueue.TryDequeue(out var a))
        {
            try { a(); } catch (Exception e) { Plugin.Log("[UIDevTools] web job: " + e.Message, true); }
        }
    }

    private static T OnMain<T>(Func<T> f, int timeoutMs = 3000)
    {
        var tcs = new TaskCompletionSource<T>(TaskCreationOptions.RunContinuationsAsynchronously);
        mainQueue.Enqueue(() =>
        {
            try { tcs.SetResult(f()); } catch (Exception e) { tcs.SetException(e); }
        });
        if (!tcs.Task.Wait(timeoutMs)) { throw new TimeoutException("game did not respond (loading?)"); }
        return tcs.Task.Result;
    }


    // ------------------------------------------------------------------ HTTP

    private static void AcceptLoop()
    {
        while (running)
        {
            try
            {
                var client = listener!.AcceptTcpClient();
                ThreadPool.QueueUserWorkItem(_ => Handle(client));
            }
            catch when (!running) { break; }
            catch (Exception e) { Plugin.Log("[UIDevTools] accept: " + e.Message, true); Thread.Sleep(200); }
        }
    }

    private static long lastRequestTick;
    /// <summary>Редактор опрашивал игру в последние 5 секунд.</summary>
    public static bool ActiveRecently =>
        Frames.ActiveStreams > 0 || Environment.TickCount64 - Interlocked.Read(ref lastRequestTick) < 5000;

    private static void Handle(TcpClient client)
    {
        Interlocked.Exchange(ref lastRequestTick, Environment.TickCount64);
        using (client)
        {
            try
            {
                client.ReceiveTimeout = 5000;
                var stream = client.GetStream();
                var (method, path, query, body) = ReadRequest(stream);
                if (method == "") { return; }
                if (path == "/ws/frames" && Frames.IsUpgrade(lastHeaders.Value!))
                {
                    client.ReceiveTimeout = 0;       // поток живёт, пока открыт редактор
                    client.NoDelay = true;
                    Frames.RunStream(stream, lastHeaders.Value!, query);
                    return;
                }
                try
                {
                    Route(stream, method, path, query, body);
                }
                catch (Exception e)
                {
                    Respond(stream, 500, "application/json", Json(new { error = e.Message }));
                }
            }
            catch { /* клиент ушёл */ }
        }
    }

    /// <summary>Заголовки последнего запроса этого потока (у каждого соединения свой поток).</summary>
    private static readonly ThreadLocal<Dictionary<string, string>> lastHeaders = new(() => new Dictionary<string, string>());

    private static (string Method, string Path, Dictionary<string, string> Query, string Body) ReadRequest(NetworkStream s)
    {
        var buf = new List<byte>(4096);
        int b, prev3 = 0;
        // заголовки до \r\n\r\n
        while ((b = s.ReadByte()) != -1)
        {
            buf.Add((byte)b);
            prev3 = (prev3 << 8 | b) & 0x7FFFFFFF;
            if (buf.Count >= 4 && buf[^4] == 13 && buf[^3] == 10 && buf[^2] == 13 && buf[^1] == 10) { break; }
            if (buf.Count > 65536) { break; }
        }
        if (buf.Count == 0) { return ("", "", new(), ""); }
        string head = Encoding.UTF8.GetString(buf.ToArray());
        var lines = head.Split("\r\n");
        var first = lines[0].Split(' ');
        if (first.Length < 2) { return ("", "", new(), ""); }
        int contentLength = 0;
        var headers = new Dictionary<string, string>();
        foreach (var l in lines.Skip(1))
        {
            int i = l.IndexOf(':');
            if (i <= 0) { continue; }
            string name = l.Substring(0, i).Trim().ToLowerInvariant(), value = l.Substring(i + 1).Trim();
            headers[name] = value;
            if (name == "content-length") { int.TryParse(value, out contentLength); }
        }
        lastHeaders.Value = headers;
        string body = "";
        if (contentLength > 0)
        {
            var data = new byte[contentLength];
            int read = 0;
            while (read < contentLength)
            {
                int r = s.Read(data, read, contentLength - read);
                if (r <= 0) { break; }
                read += r;
            }
            body = Encoding.UTF8.GetString(data, 0, read);
        }
        string target = first[1];
        var query = new Dictionary<string, string>();
        int q = target.IndexOf('?');
        string path = q >= 0 ? target.Substring(0, q) : target;
        if (q >= 0)
        {
            foreach (var kv in target.Substring(q + 1).Split('&', StringSplitOptions.RemoveEmptyEntries))
            {
                var p = kv.Split('=', 2);
                query[Uri.UnescapeDataString(p[0])] = p.Length > 1 ? Uri.UnescapeDataString(p[1]) : "";
            }
        }
        return (first[0], path, query, body);
    }

    private static void Respond(NetworkStream s, int code, string type, byte[] body)
    {
        string status = code switch { 200 => "OK", 404 => "Not Found", _ => "Error" };
        string head = $"HTTP/1.1 {code} {status}\r\nContent-Type: {type}\r\nContent-Length: {body.Length}\r\n" +
                      "Cache-Control: no-store\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n";
        var h = Encoding.ASCII.GetBytes(head);
        s.Write(h, 0, h.Length);
        s.Write(body, 0, body.Length);
        s.Flush();
    }

    private static readonly JsonSerializerOptions jsonOpts = new() { PropertyNamingPolicy = null };
    private static byte[] Json(object o) => JsonSerializer.SerializeToUtf8Bytes(o, jsonOpts);

    private static void Route(NetworkStream s, string method, string path, Dictionary<string, string> q, string body)
    {
        const string J = "application/json; charset=utf-8";
        JsonElement req = default;
        if (method == "POST" && body.Length > 0) { req = JsonDocument.Parse(body).RootElement.Clone(); }

        switch (path)
        {
            case "/":
            case "/index.html":
            case "/editor.html":
                string file = Path.Combine(modDir ?? "", "editor.html");
                if (!File.Exists(file)) { Respond(s, 404, "text/plain", Encoding.UTF8.GetBytes("editor.html not found next to UIDevTools.dll")); return; }
                Respond(s, 200, "text/html; charset=utf-8", File.ReadAllBytes(file));
                return;

            case "/api/state":
                long known = q.TryGetValue("v", out var vs) && long.TryParse(vs, out var vv) ? vv : -1;
                Respond(s, 200, J, OnMain(() => Api.State(known)));
                return;

            case "/api/props":
                int pid = int.Parse(q["id"]);
                Respond(s, 200, J, OnMain(() => Api.Props(pid)));
                return;

            case "/api/set":
                Respond(s, 200, J, OnMain(() => Api.Set(req.GetProperty("id").GetInt32(), req.GetProperty("prop").GetString()!, req.GetProperty("value").GetString()!)));
                return;

            case "/api/rect":
                Respond(s, 200, J, OnMain(() => Api.SetRect(req.GetProperty("id").GetInt32(),
                    req.GetProperty("x").GetInt32(), req.GetProperty("y").GetInt32(),
                    req.GetProperty("w").GetInt32(), req.GetProperty("h").GetInt32())));
                return;

            case "/api/revert":
                Respond(s, 200, J, OnMain(() => Api.Revert(req.GetProperty("id").GetInt32())));
                return;

            case "/api/select":
                int sid = req.GetProperty("id").GetInt32();
                Respond(s, 200, J, OnMain(() => { Inspector.ExternalSelect(ById(sid)); return Json(new { ok = true }); }));
                return;

            case "/api/hover":
                int hid = req.GetProperty("id").GetInt32();
                OnMain(() => { Inspector.ExternalHover = hid > 0 ? ById(hid) : null; return 0; });
                Respond(s, 200, J, Json(new { ok = true }));
                return;

            case "/api/input":
                Remote.Receive(req);
                Respond(s, 200, J, Json(new { ok = true }));
                return;

            case "/api/export":
                Respond(s, 200, J, OnMain(() => Json(new { ok = Store.Save(), file = Store.FilePath, count = Store.Edits.Count })));
                return;

            case "/api/edits":
                Respond(s, 200, J, OnMain(() => Json(Store.Overview().Select(e => new
                {
                    Id = e.Live != null ? IdOf(e.Live) : 0,
                    e.Screen, e.Path, e.Type, e.UserData, e.Text, e.Props, e.Code, Added = e.IsAdded
                }).ToList())));
                return;

            case "/api/lang":
                string newLang = req.GetProperty("lang").GetString() ?? "en";
                OnMain(() => { Lang.Set(newLang); Inspector.LanguageChanged(); return 0; });
                Respond(s, 200, J, Json(new { lang = Lang.Current }));
                return;

            case "/api/kinds":
                Respond(s, 200, J, Json(Added.Kinds.Select(k => new { type = k.Type, label = k.Label }).ToList()));
                return;

            case "/api/add":
                int apid = req.GetProperty("parent").GetInt32();
                string atype = req.GetProperty("type").GetString()!;
                Respond(s, 200, J, OnMain(() =>
                {
                    var parent = ById(apid) ?? throw new Exception(Lang.L("the parent is gone (select it again)", "родитель пропал (выберите заново)"));
                    var c = Added.Create(parent, atype);
                    return Api.Props(IdOf(c));
                }));
                return;

            case "/api/remove":
                int rid = req.GetProperty("id").GetInt32();
                Respond(s, 200, J, OnMain(() =>
                {
                    var c = ById(rid) ?? throw new Exception(Lang.L("the element is gone", "элемент пропал"));
                    int parentId = c.Parent != null ? IdOf(c.Parent) : 0;
                    Added.Remove(c);
                    return Json(new { ok = true, parent = parentId });
                }));
                return;

            case "/api/code":
                int cid = int.Parse(q["id"]);
                Respond(s, 200, J, OnMain(() =>
                {
                    var c = ById(cid) ?? throw new Exception("element is gone (re-select)");
                    var e = Store.Find(c);
                    return Json(new { code = e == null ? "" : Store.Snippet(e) });
                }));
                return;

            case "/api/canvas":
                int cw = Math.Clamp(req.GetProperty("w").GetInt32(), 320, 7680), ch = Math.Clamp(req.GetProperty("h").GetInt32(), 240, 4320);
                Respond(s, 200, J, OnMain(() =>
                {
                    if (ResizeCanvas == null) { throw new Exception(Lang.L("the canvas size can only be changed in the standalone editor", "размер холста меняется только в standalone-редакторе")); }
                    ResizeCanvas(cw, ch);
                    return Json(new { ok = true, w = cw, h = ch });
                }));
                return;

            case "/api/relayout":
                int lid = req.ValueKind == JsonValueKind.Object && req.TryGetProperty("id", out var lidv) ? lidv.GetInt32() : 0;
                Respond(s, 200, J, OnMain(() =>
                {
                    if (lid > 0) { ToxesFoxes.Baro.UiLayout.Force(ById(lid) ?? throw new Exception(Lang.L("the element is gone", "элемент пропал"))); }
                    else { foreach (var r in Inspector.Roots()) { ToxesFoxes.Baro.UiLayout.Force(r); } }
                    return Json(new { ok = true });
                }));
                return;

            case "/api/elementpng":
                int eid = int.Parse(q["id"]);
                int margin = q.TryGetValue("margin", out var ms) && int.TryParse(ms, out var mv) ? mv : 8;
                var comp = OnMain(() => ById(eid) ?? throw new Exception(Lang.L("the element is gone", "элемент пропал")));
                Respond(s, 200, "image/png", Frames.ElementPng(comp, margin));
                return;

            case "/api/shot":
                int step = q.TryGetValue("step", out var st) && int.TryParse(st, out var sv) ? Math.Clamp(sv, 1, 4) : 1;
                Respond(s, 200, "image/png", Frames.Png(step));
                return;

            default:
                Respond(s, 404, "text/plain", Encoding.UTF8.GetBytes("not found"));
                return;
        }
    }
}
