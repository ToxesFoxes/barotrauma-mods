using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Loader;

namespace UIDevTools.Standalone;

/// <summary>
/// UIDevTools.Standalone [-baro путь] [-size 3440x1440] [-file edits.json] [-lang English] [-hud 1] [-open]
///
/// Поднимает интерфейс Barotrauma без игры (скрытое окно) и тот же браузерный редактор на 127.0.0.1:7878:
/// пустой холст заданного разрешения, добавление и правка элементов со стилями игры, экспорт в edits.json и C#.
/// </summary>
public static class Program
{
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool SetDllDirectory(string lpPathName);

    public static int Main(string[] args)
    {
        var opt = Options.Parse(args);
        if (opt.Help) { Options.PrintHelp(); return 0; }
        string? baroDir = opt.BaroDir ?? Environment.GetEnvironmentVariable("BAROTRAUMA_DIR") ?? BuiltBaroDir();
        if (baroDir == null || !File.Exists(Path.Combine(baroDir, "Barotrauma.dll")))
        {
            Console.Error.WriteLine("Barotrauma.dll not found. Pass the game folder: -baro \"D:\\SteamLibrary\\steamapps\\common\\Barotrauma\"");
            return 2;
        }
        baroDir = Path.GetFullPath(baroDir);
        RegisterResolvers(baroDir);
        return Run(baroDir, opt);
    }

    /// <summary>Путь к игре, с которым собирали (AssemblyMetadata BaroDir из Directory.Build.props).</summary>
    private static string? BuiltBaroDir() =>
        typeof(Program).Assembly.GetCustomAttributes<AssemblyMetadataAttribute>().FirstOrDefault(a => a.Key == "BaroDir")?.Value;

    /// <summary>
    /// Библиотеки игры ищем в её папке, рабочая папка - папка игры (контент читается по относительным путям).
    /// Приём из BaroUiPreview (lurmou, MIT, github.com/lurmou/BaroUiPreview), BaroUiHost.RegisterResolvers.
    /// </summary>
    private static void RegisterResolvers(string baroDir)
    {
        Environment.CurrentDirectory = baroDir;
        if (OperatingSystem.IsWindows())
        {
            string path = Environment.GetEnvironmentVariable("PATH") ?? "";
            Environment.SetEnvironmentVariable("PATH", $"{baroDir};{Path.Combine(baroDir, "x64")};{path}");
            try { SetDllDirectory(baroDir); } catch { }
        }
        AssemblyLoadContext.Default.Resolving += (alc, name) =>
        {
            string candidate = Path.Combine(baroDir, name.Name + ".dll");
            return File.Exists(candidate) ? alc.LoadFromAssemblyPath(candidate) : null;
        };
    }

    /// <summary>Отдельный метод: типы игры JIT разрешит только после того, как резолвер уже подключён.</summary>
    [MethodImpl(MethodImplOptions.NoInlining)]
    private static int Run(string baroDir, Options opt)
    {
        try
        {
            using var game = new StandaloneGame(baroDir, opt);
            game.Run();
            return 0;
        }
        catch (Exception e)
        {
            Console.Error.WriteLine(e);
            return 1;
        }
    }
}

public sealed class Options
{
    public string? BaroDir;
    public int Width = 3440, Height = 1440;
    public string? EditsFile;
    public string Language = "English";
    public float HudScale = 1f;
    public bool Open, Help;

    public static Options Parse(string[] args)
    {
        var o = new Options();
        for (int i = 0; i < args.Length; i++)
        {
            string a = args[i].TrimStart('-').ToLowerInvariant();
            string Next() => i + 1 < args.Length ? args[++i] : "";
            switch (a)
            {
                case "baro": o.BaroDir = Next(); break;
                case "size":
                    var p = Next().ToLowerInvariant().Split('x');
                    if (p.Length == 2 && int.TryParse(p[0], out int w) && int.TryParse(p[1], out int h)) { o.Width = w; o.Height = h; }
                    break;
                case "file": o.EditsFile = Next(); break;
                case "lang": o.Language = Next(); break;
                case "hud": if (float.TryParse(Next(), System.Globalization.NumberStyles.Float, System.Globalization.CultureInfo.InvariantCulture, out float s)) { o.HudScale = s; } break;
                case "open": o.Open = true; break;
                case "h": case "help": case "?": o.Help = true; break;
            }
        }
        return o;
    }

    public static void PrintHelp()
    {
        Console.WriteLine("UIDevTools.Standalone - Barotrauma UI editor without the game");
        Console.WriteLine("  -baro <dir>     game folder (default: the one it was built with, or BAROTRAUMA_DIR)");
        Console.WriteLine("  -size WxH       canvas resolution, e.g. 3440x1440, 2560x1440, 1920x1080 (default 3440x1440)");
        Console.WriteLine("  -file <path>    edits file (default: standalone-edits.json next to the exe)");
        Console.WriteLine("  -lang <name>    game text language, e.g. English, Russian (default English)");
        Console.WriteLine("  -hud <scale>    HUD scale (default 1)");
        Console.WriteLine("  -open           open the editor in the browser");
    }
}
