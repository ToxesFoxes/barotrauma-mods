using System;
using System.IO;
using System.Reflection;
using Barotrauma;
using Barotrauma.Plugins;
using HarmonyLib;
using Microsoft.Xna.Framework;
using Microsoft.Xna.Framework.Graphics;

namespace UIDevTools;

/// <summary>
/// UI DevTools - инспектор интерфейса в игре по образцу Chrome DevTools.
/// F12 / Ctrl+Shift+I - открыть, Ctrl+Shift+C - выбрать элемент мышью.
/// Правки пишутся в edits.json рядом с DLL (кнопка Export) и, по желанию,
/// применяются заново при каждом появлении элемента (галка «Apply saved edits»).
/// </summary>
public sealed class Plugin : IBarotraumaPlugin
{
    private const string HarmonyId = "toxesfoxes.uidevtools";
    private Harmony? harmony;

    public void Init()
    {
        string? dir = Path.GetDirectoryName(Assembly.GetExecutingAssembly().Location);
        Store.FilePath = string.IsNullOrEmpty(dir) ? null : Path.Combine(dir, "edits.json");
        Store.Load();
        Lang.Load(dir);

        harmony = new Harmony(HarmonyId);
        var update = AccessTools.Method(typeof(GUI), nameof(GUI.Update));
        harmony.Patch(update,
            prefix: new HarmonyMethod(typeof(Plugin), nameof(GuiUpdatePrefix)),
            postfix: new HarmonyMethod(typeof(Plugin), nameof(GuiUpdatePostfix)));

        // подсветку рисуем перед курсором; если метода нет - после всего GUI.Draw
        var drawCursor = AccessTools.Method(typeof(GUI), "DrawCursor");
        if (drawCursor != null)
        {
            harmony.Patch(drawCursor, prefix: new HarmonyMethod(typeof(Plugin), nameof(DrawCursorPrefix)));
        }
        else
        {
            harmony.Patch(AccessTools.Method(typeof(GUI), nameof(GUI.Draw)),
                postfix: new HarmonyMethod(typeof(Plugin), nameof(GuiDrawPostfix)));
        }

        var gameDraw = AccessTools.Method(typeof(GameMain), "Draw");
        if (gameDraw != null)
        {
            harmony.Patch(gameDraw, postfix: new HarmonyMethod(typeof(Plugin), nameof(GameDrawPostfix)));
        }

        // пока открыт браузерный редактор, игра без фокуса не должна открывать меню паузы
        harmony.Patch(AccessTools.Method(typeof(GUI), nameof(GUI.TogglePauseMenu), Type.EmptyTypes),
            prefix: new HarmonyMethod(typeof(Plugin), nameof(TogglePauseMenuPrefix)));

        Remote.Patch(harmony);
        Server.Start(dir);

        Log($"[UIDevTools] loaded: F12 or Ctrl+Shift+I = inspector, Ctrl+Shift+C = pick; web editor {(Server.Port > 0 ? Server.Url : "off")}; {Store.Edits.Count} saved edit(s), auto-apply {(Store.AutoApply ? "on" : "off")}", false);
    }

    private static bool TogglePauseMenuPrefix() =>
        GameMain.WindowActive || GUI.PauseMenuOpen || !Server.ActiveRecently;

    private static void GameDrawPostfix()
    {
        try { Frames.AfterGameDraw(); }
        catch (Exception e) { LogOnce("draw", e); }
    }

    public void OnContentLoaded() { }

    public void Dispose()
    {
        Inspector.Open = false;
        Remote.Stop();
        Server.Stop();
        harmony?.UnpatchSelf();
        harmony = null;
    }

    private static void GuiUpdatePrefix()
    {
        try { Inspector.BeforeGuiUpdate(); }
        catch (Exception e) { LogOnce("prefix", e); }
    }

    private static void GuiUpdatePostfix(float deltaTime)
    {
        try { Server.PumpMainThread(); }
        catch (Exception e) { LogOnce("web", e); }
        try { Inspector.AfterGuiUpdate(deltaTime); }
        catch (Exception e) { LogOnce("postfix", e); }
    }

    private static void DrawCursorPrefix(SpriteBatch spriteBatch)
    {
        try { Frames.CaptureInGui(spriteBatch); }
        catch (Exception e) { LogOnce("capture", e); }
        Inspector.DrawOverlay(spriteBatch);
    }

    private static void GuiDrawPostfix(SpriteBatch spriteBatch) => Inspector.DrawOverlay(spriteBatch);

    private static string? lastError;
    private static void LogOnce(string where, Exception e)
    {
        string msg = $"[UIDevTools] {where}: {e.GetType().Name}: {e.Message}";
        if (msg == lastError) { return; }
        lastError = msg;
        Log(msg + "\n" + e.StackTrace, true);
    }

    private static IDebugConsole? console;
    public static void Log(string msg, bool warn)
    {
        console ??= PluginServiceProvider.GetService<IDebugConsole>();
        console.NewMessage(msg, warn ? Color.Yellow : Color.Lime);
    }
}
