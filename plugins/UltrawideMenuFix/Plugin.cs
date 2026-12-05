using System;
using System.Collections;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Reflection.Emit;
using Barotrauma;
using Barotrauma.Plugins;
using HarmonyLib;
using Microsoft.Xna.Framework;

namespace UltrawideMenuFix;

/// <summary>
/// 1) На экранах шире 2.3:1 игра считает ширину интерфейса как высота*16/9 и верстает
///    главное меню в рамке этой ширины, прижатой влево. Растягиваем рамку на весь экран,
///    а логотипу возвращаем прежний размер.
/// 2) Панели главного меню (загрузка, новая игра, настройки, сервер, обучение) можно
///    перетаскивать за рамку и пустые места. Двойной клик возвращает на место.
///    Позиции хранятся в positions.txt рядом с DLL.
/// Плагин, а не Lua: LuaCs выгружает Lua-скрипты в главном меню.
/// </summary>
public sealed class Plugin : IBarotraumaPlugin
{
    private const string HarmonyId = "toxesfoxes.ultrawidemenufix";

    // как игра создаёт логотип: RectTransform(0.4, 0.25) от рамки, якорь BottomRight, отступ 0.08
    private static readonly Vector2 TitleRelativeSize = new Vector2(0.4f, 0.25f);
    private const float TitleRelativeOffsetX = 0.08f;

    private static readonly FieldInfo? MenuTabsField = AccessTools.Field(typeof(MainMenuScreen), "menuTabs");
    private static readonly FieldInfo? ButtonsParentField = AccessTools.Field(typeof(MainMenuScreen), "buttonsParent");

    private Harmony? harmony;
    private static bool reported;
    private static string? positionsFile;
    private static readonly Dictionary<string, Point> savedOffsets = new();
    private static readonly List<(string Name, GUIFrame Tab, GUIComponent Host, GUIDragHandle Handle)> handles = new();
    private static readonly HashSet<GUIFrame> handledTabs = new();
    private static readonly HashSet<GUIComponent> handledHosts = new();
    private static bool wasDragging;

    private static Plugin? instanceRef;

    public void Init()
    {
        instanceRef = this;
        string? dir = Path.GetDirectoryName(Assembly.GetExecutingAssembly().Location);
        positionsFile = string.IsNullOrEmpty(dir) ? null : Path.Combine(dir, "positions.txt");
        LoadPositions();

        harmony = new Harmony(HarmonyId);
        harmony.Patch(
            AccessTools.Method(typeof(MainMenuScreen), nameof(MainMenuScreen.AddToGUIUpdateList)),
            postfix: new HarmonyMethod(typeof(Plugin), nameof(AddToGUIUpdateListPostfix)));
        harmony.Patch(
            AccessTools.Method(typeof(RoundSummary), nameof(RoundSummary.CreateSummaryFrame)),
            postfix: new HarmonyMethod(typeof(Plugin), nameof(CreateSummaryFramePostfix)));
        harmony.Patch(
            AccessTools.Method(typeof(GUI), nameof(GUI.Update)),
            postfix: new HarmonyMethod(typeof(Plugin), nameof(GuiUpdatePostfix)));
        Log($"[UltrawideMenuFix] loaded, screen {GameMain.GraphicsWidth}x{GameMain.GraphicsHeight}, ui width {GUI.UIWidth}");
    }

    public void OnContentLoaded()
    {
        TryPatchDlc();
    }

    //------------------------------------------------------------------ окно аванпоста (DLC Home & Harbor)

    // OutpostManagementUI.CreateUI создаёт окно как RectTransform(Vector2.One, GUI.Canvas) - это ширина
    // холста (GUI.UIWidth = 2560), прижатая влево. Подменяем этот Vector2.One на «ширину экрана»
    // (как GUICanvas.Size), тогда вся вёрстка окна сразу считается под 3440.
    private static bool dlcPatched;
    private static int dlcTries;

    private void TryPatchDlc()
    {
        if (dlcPatched || harmony == null) { return; }
        dlcTries++;
        Type? t = AccessTools.TypeByName("HomeAndHarbor.OutpostManagementUI");
        MethodInfo? m = t == null ? null : AccessTools.Method(t, "CreateUI");
        if (m == null) { return; }
        try
        {
            harmony.Patch(m, transpiler: new HarmonyMethod(typeof(Plugin), nameof(OutpostUITranspiler)));
            dlcPatched = true;
            Log($"[UltrawideMenuFix] DLC outpost UI patched");
        }
        catch (Exception e)
        {
            dlcPatched = true;   // не пытаться каждый кадр
            Log("[UltrawideMenuFix] DLC outpost UI patch failed: " + e.Message);
        }
    }

    public static Vector2 FullCanvasSize() => new Vector2((float)GameMain.GraphicsWidth / GUI.UIWidth, 1f);

    private static IEnumerable<CodeInstruction> OutpostUITranspiler(IEnumerable<CodeInstruction> instructions)
    {
        MethodInfo one = AccessTools.PropertyGetter(typeof(Vector2), nameof(Vector2.One));
        MethodInfo canvas = AccessTools.PropertyGetter(typeof(GUI), nameof(GUI.Canvas));
        MethodInfo full = AccessTools.Method(typeof(Plugin), nameof(FullCanvasSize));
        var list = instructions.ToList();
        int replaced = 0;
        for (int i = 0; i + 1 < list.Count; i++)
        {
            if (list[i].Calls(one) && list[i + 1].Calls(canvas))
            {
                var c = new CodeInstruction(OpCodes.Call, full);
                c.labels.AddRange(list[i].labels);
                list[i] = c;
                replaced++;
            }
        }
        Log($"[UltrawideMenuFix] DLC outpost UI: {replaced} frame(s) widened");
        return list;
    }

    public void Dispose()
    {
        foreach (var (_, _, host, handle) in handles)
        {
            host.RemoveChild(handle);
        }
        handles.Clear();
        handledTabs.Clear();
        handledHosts.Clear();
        harmony?.UnpatchSelf();
        harmony = null;
    }

    private static void AddToGUIUpdateListPostfix(MainMenuScreen __instance)
    {
        try
        {
            StretchFrame(__instance);
            AttachDragHandles(__instance);
            FixSettingsMenu(__instance);
            HandleDragState();
        }
        catch (Exception e)
        {
            Log("[UltrawideMenuFix] error: " + e.Message);
        }
    }

    //------------------------------------------------------------------ экран итогов раунда

    // Итоги раунда (команда, репутация, задания): сначала игра строит их во всю ширину экрана, а потом
    // (при смене экрана) холст интерфейса ужимается до GUI.UIWidth = высота*16/9, прижатого влево, и рамка
    // ужимается вместе с ним. Держим рамку в той ширине, в какой она была создана: каждый кадр (GUI.Update)
    // возвращаем ей ширину; если создана узкой - просто ставим по центру экрана.
    private static GUIFrame? summaryFrame;
    private static int summaryCreatedWidth;

    private static void CreateSummaryFramePostfix(GUIFrame __result)
    {
        summaryFrame = __result;
        summaryCreatedWidth = __result?.Rect.Width ?? 0;
        Log($"[UltrawideMenuFix] round summary created {summaryCreatedWidth} on {GameMain.GraphicsWidth}");
    }

    private static void GuiUpdatePostfix()
    {
        // экран перехода «Пожалуйста, подождите»: итоги раунда переносятся в рамку экрана (ширина холста,
        // прижата влево) и центрируются по ней. Сдвигаем рамку экрана на середину монитора.
        try
        {
            if (Screen.Selected is RoundSummaryScreen rss && rss.Frame != null)
            {
                RectTransform srt = rss.Frame.RectTransform;
                int w = srt.Rect.Width;
                Point want = w > 0 && w < GameMain.GraphicsWidth - 2 ? new Point((GameMain.GraphicsWidth - w) / 2, 0) : Point.Zero;
                if (srt.ScreenSpaceOffset != want)
                {
                    srt.ScreenSpaceOffset = want;
                    Log($"[UltrawideMenuFix] transition screen {w} centered on {GameMain.GraphicsWidth}");
                }
            }
        }
        catch (Exception e)
        {
            Log("[UltrawideMenuFix] transition screen error: " + e.Message);
        }
        // DLC мог загрузиться позже: ещё несколько попыток пропатчить
        if (!dlcPatched && dlcTries < 30 && (Timing.TotalTime % 2.0) < 0.02) { instanceRef?.TryPatchDlc(); }

        GUIFrame? frame = summaryFrame;
        if (frame == null) { return; }
        try
        {
            int full = GameMain.GraphicsWidth;
            int cur = frame.Rect.Width;
            if (cur <= 0) { return; }
            RectTransform rt = frame.RectTransform;
            if (summaryCreatedWidth >= full - 2)
            {
                // была во всю ширину - вернуть ширину (панели рассчитаны под неё)
                if (cur < full - 2)
                {
                    rt.RelativeSize = new Vector2(rt.RelativeSize.X * full / cur, rt.RelativeSize.Y);
                    rt.ScreenSpaceOffset = Point.Zero;
                    Log($"[UltrawideMenuFix] round summary {cur} -> {frame.Rect.Width}");
                }
            }
            else
            {
                // создана узкой - по центру экрана
                Point want = new Point((full - cur) / 2, 0);
                if (rt.ScreenSpaceOffset != want) { rt.ScreenSpaceOffset = want; }
            }
        }
        catch (Exception e)
        {
            summaryFrame = null;
            Log("[UltrawideMenuFix] round summary error: " + e.Message);
        }
    }

    //------------------------------------------------------------------ ширина рамки и логотип

    private static void StretchFrame(MainMenuScreen screen)
    {
        RectTransform rt = screen.Frame.RectTransform;
        int full = GameMain.GraphicsWidth;
        int cur = rt.Rect.Width;
        if (!reported)
        {
            reported = true;
            Log($"[UltrawideMenuFix] main menu frame width {cur}, screen {full}");
        }
        if (cur <= 0 || Math.Abs(cur - full) <= 2) { return; }
        rt.RelativeSize = new Vector2(rt.RelativeSize.X * full / cur, rt.RelativeSize.Y);

        // всё остальное задано в долях от ширины рамки: возвращаем размеры как у рамки шириной GUI.UIWidth
        float k = (float)GUI.UIWidth / rt.Rect.Width;

        // панели меню (настройки, загрузка, новая игра...) и левый столбец кнопок
        if (MenuTabsField?.GetValue(screen) is IDictionary tabs)
        {
            foreach (DictionaryEntry entry in tabs)
            {
                if (entry.Value is GUIFrame tab && entry.Key.ToString() != "Credits")
                {
                    ShrinkX(tab.RectTransform, k);
                }
            }
        }
        if (ButtonsParentField?.GetValue(screen) is GUIComponent buttons)
        {
            ShrinkX(buttons.RectTransform, k);
        }

        // логотип и его тень
        foreach (GUIComponent child in screen.Frame.Children)
        {
            if (child is not GUIImage img) { continue; }
            RectTransform irt = img.RectTransform;
            if (irt.Anchor != Anchor.BottomRight) { continue; }
            if (Math.Abs(irt.RelativeSize.Y - TitleRelativeSize.Y) > 0.001f) { continue; }
            irt.RelativeSize = new Vector2(TitleRelativeSize.X * k, TitleRelativeSize.Y);
            irt.RelativeOffset = new Vector2(TitleRelativeOffsetX * k, irt.RelativeOffset.Y);
        }
        Log($"[UltrawideMenuFix] main menu frame {cur} -> {rt.Rect.Width}");
    }

    // исходные относительные размеры запоминаем один раз, чтобы повторный вызов не ужимал дважды
    private static readonly Dictionary<RectTransform, Vector2> originalSizes = new();

    private static void ShrinkX(RectTransform rt, float k)
    {
        if (!originalSizes.TryGetValue(rt, out Vector2 orig))
        {
            orig = rt.RelativeSize;
            originalSizes[rt] = orig;
        }
        rt.RelativeSize = new Vector2(orig.X * k, orig.Y);
    }

    //------------------------------------------------------------------ перетаскивание панелей

    private static void AttachDragHandles(MainMenuScreen screen)
    {
        if (MenuTabsField?.GetValue(screen) is not IDictionary tabs) { return; }
        foreach (DictionaryEntry entry in tabs)
        {
            if (entry.Value is not GUIFrame tab || handledTabs.Contains(tab)) { continue; }
            string name = entry.Key.ToString() ?? "";
            handledTabs.Add(tab);
            if (name == "Credits" || name == "Empty") { continue; }
            AttachHandle(name, tab, tab);
            if (savedOffsets.TryGetValue(name, out Point offset))
            {
                tab.RectTransform.ScreenSpaceOffset = offset;
            }
        }
    }

    /// <summary>
    /// Ручка-подложка внутри host, двигает панель tab. Кладём первой дочкой,
    /// чтобы кнопки и списки ловили мышь раньше неё: тянется панель за рамку и пустые места.
    /// </summary>
    private static void AttachHandle(string name, GUIFrame tab, GUIComponent host)
    {
        if (handledHosts.Contains(host)) { return; }
        handledHosts.Add(host);
        var handle = new GUIDragHandle(new RectTransform(Vector2.One, host.RectTransform), tab.RectTransform, style: null)
        {
            ToolTip = "Тяни, чтобы передвинуть. Двойной клик: вернуть на место.",
        };
        handle.RectTransform.SetAsFirstChild();
        handles.Add((name, tab, host, handle));
    }

    //------------------------------------------------------------------ окно настроек

    private static readonly Type? SettingsMenuType = AccessTools.TypeByName("Barotrauma.SettingsMenu");
    private static readonly PropertyInfo? SettingsInstanceProp = SettingsMenuType == null ? null : AccessTools.Property(SettingsMenuType, "Instance");
    private static readonly FieldInfo? SettingsMainFrameField = SettingsMenuType == null ? null : AccessTools.Field(SettingsMenuType, "mainFrame");
    private static readonly FieldInfo? SettingsTabberField = SettingsMenuType == null ? null : AccessTools.Field(SettingsMenuType, "tabber");
    private static readonly FieldInfo? SettingsContentField = SettingsMenuType == null ? null : AccessTools.Field(SettingsMenuType, "contentFrame");
    private static readonly FieldInfo? SettingsBottomField = SettingsMenuType == null ? null : AccessTools.Field(SettingsMenuType, "bottom");
    private static object? fixedSettingsMenu;

    // игра: столбец иконок 0.06, содержимое 0.92 (и нижние кнопки той же ширины)
    private const float SettingsTabberWidth = 0.04f;
    private const float SettingsContentWidth = 0.94f;

    private static void FixSettingsMenu(MainMenuScreen screen)
    {
        object? menu = SettingsInstanceProp?.GetValue(null);
        if (menu == null || ReferenceEquals(menu, fixedSettingsMenu)) { return; }
        if (MenuTabsField?.GetValue(screen) is not IDictionary tabs) { return; }

        GUIFrame? settingsTab = null;
        foreach (DictionaryEntry entry in tabs)
        {
            if (entry.Key.ToString() == "Settings") { settingsTab = entry.Value as GUIFrame; }
        }
        if (SettingsMainFrameField?.GetValue(menu) is not GUIFrame mainFrame || settingsTab == null) { return; }
        // окно настроек из меню паузы и т.п. не трогаем
        if (mainFrame.RectTransform.Parent != settingsTab.RectTransform) { return; }
        fixedSettingsMenu = menu;

        // иконки вкладок квадратные по ширине столбца: ужимаем столбец, отдаём место содержимому
        if (SettingsTabberField?.GetValue(menu) is GUILayoutGroup tabber)
        {
            tabber.RectTransform.RelativeSize = new Vector2(SettingsTabberWidth, tabber.RectTransform.RelativeSize.Y);
            if (SettingsContentField?.GetValue(menu) is GUIComponent content)
            {
                content.RectTransform.RelativeSize = new Vector2(SettingsContentWidth, content.RectTransform.RelativeSize.Y);
            }
            if (SettingsBottomField?.GetValue(menu) is GUILayoutGroup bottom)
            {
                bottom.RectTransform.RelativeSize = new Vector2(SettingsContentWidth, bottom.RectTransform.RelativeSize.Y);
                bottom.Recalculate();
            }
            (tabber.Parent as GUILayoutGroup)?.Recalculate();
            tabber.Recalculate();
        }

        // сама панель настроек прозрачная и целиком закрыта окном: ручку кладём в окно
        AttachHandle("Settings", settingsTab, mainFrame);
    }

    private static void HandleDragState()
    {
        bool dragging = false;
        foreach (var (_, tab, _, handle) in handles)
        {
            if (handle.Dragging) { dragging = true; }
            if (PlayerInput.DoubleClicked() && GUI.MouseOn == handle)
            {
                tab.RectTransform.ScreenSpaceOffset = Point.Zero;
                SavePositions();
            }
        }
        if (wasDragging && !dragging) { SavePositions(); }
        wasDragging = dragging;
    }

    private static void LoadPositions()
    {
        savedOffsets.Clear();
        if (positionsFile == null || !File.Exists(positionsFile)) { return; }
        foreach (string line in File.ReadAllLines(positionsFile))
        {
            string[] parts = line.Split(' ', StringSplitOptions.RemoveEmptyEntries);
            if (parts.Length == 3
                && int.TryParse(parts[1], NumberStyles.Integer, CultureInfo.InvariantCulture, out int x)
                && int.TryParse(parts[2], NumberStyles.Integer, CultureInfo.InvariantCulture, out int y))
            {
                savedOffsets[parts[0]] = new Point(x, y);
            }
        }
    }

    private static void SavePositions()
    {
        if (positionsFile == null) { return; }
        var lines = new List<string>();
        foreach (var (name, tab, _, _) in handles)
        {
            Point p = tab.RectTransform.ScreenSpaceOffset;
            savedOffsets[name] = p;
        }
        foreach (var kv in savedOffsets)
        {
            lines.Add(string.Create(CultureInfo.InvariantCulture, $"{kv.Key} {kv.Value.X} {kv.Value.Y}"));
        }
        try { File.WriteAllLines(positionsFile, lines); }
        catch (Exception e) { Log("[UltrawideMenuFix] can't save positions: " + e.Message); }
    }

    private static IDebugConsole? console;

    private static void Log(string msg)
    {
        console ??= PluginServiceProvider.GetService<IDebugConsole>();
        console.NewMessage(msg, Color.Lime);
    }
}
