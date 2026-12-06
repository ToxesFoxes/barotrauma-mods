using System;

namespace UIDevTools;

/// <summary>
/// В standalone нет консоли игры: общий код редактора пишет журнал сюда, в консоль процесса.
/// (В игровом плагине тот же Plugin.Log пишет в консоль игры.)
/// </summary>
public static class Plugin
{
    public static void Log(string msg, bool warn)
    {
        var old = Console.ForegroundColor;
        Console.ForegroundColor = warn ? ConsoleColor.Yellow : ConsoleColor.Green;
        Console.WriteLine(msg);
        Console.ForegroundColor = old;
    }
}
