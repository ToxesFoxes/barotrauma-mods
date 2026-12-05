using System;
using System.IO;

namespace UIDevTools;

/// <summary>
/// Язык интерфейса инспектора и редактора: английский основной, русский второй.
/// Общий для панели в игре и браузерного редактора, хранится в settings.txt рядом с DLL (lang=en|ru).
/// </summary>
public static class Lang
{
    public static string Current { get; private set; } = "en";
    public static bool Ru => Current == "ru";
    private static string? file;

    /// <summary>Строка на текущем языке: L("Pick", "Выбор").</summary>
    public static string L(string en, string ru) => Ru ? ru : en;

    public static void Load(string? dir)
    {
        if (string.IsNullOrEmpty(dir)) { return; }
        file = Path.Combine(dir, "settings.txt");
        try
        {
            if (!File.Exists(file)) { return; }
            foreach (var line in File.ReadAllLines(file))
            {
                var kv = line.Split('=', 2);
                if (kv.Length == 2 && kv[0].Trim() == "lang") { Current = kv[1].Trim() == "ru" ? "ru" : "en"; }
            }
        }
        catch { /* язык по умолчанию */ }
    }

    public static void Set(string lang)
    {
        Current = lang == "ru" ? "ru" : "en";
        if (file == null) { return; }
        try { File.WriteAllText(file, $"# UI DevTools: en | ru\nlang={Current}\n"); }
        catch (Exception e) { Plugin.Log("[UIDevTools] settings.txt: " + e.Message, true); }
    }
}
