using System;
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

namespace StoreCompact;

/// <summary>
/// Компактные строки в окне магазина (Store.CreateItemFrame).
/// Строка товара в игре: высота GUI.yScale * 80, иконка и кнопка - квадраты по 0.9 высоты,
/// колонка названия - 0.635 ширины строки, подписи «В продаже»/«В инвентаре» - TextScale 0.85.
/// Транспайлер меняет 80 и 0.635 на свои значения (иконка и кнопка уменьшаются вместе со строкой),
/// постфикс уменьшает подписи. Настройки - settings.txt рядом с DLL:
///   rowheight=50   (высота строки в «единицах 1080p», игра - 80)
///   nameshare=0.70 (доля ширины под название, игра - 0.635)
///   smalltext=0.72 (масштаб подписей «В продаже»/«В инвентаре», игра - 0.85)
///   nametext=0.85  (масштаб названия, игра - 0.85)
///   panelwidth=820 (макс. ширина панелей магазина в «единицах 1920», игра - 560)
///   categoryscale=0.8 (размер кнопок категорий от ширины их колонки, игра - 1)
/// </summary>
public sealed class Plugin : IBarotraumaPlugin
{
    private const string HarmonyId = "toxesfoxes.storecompact";
    private static float rowHeight = 50f;
    private static float nameShare = 0.70f;
    private static float smallText = 0.72f;
    private static float nameText = 0.85f;
    private static int panelWidth = 820;
    private static float categoryScale = 0.8f;
    private static int replaced;
    private Harmony? harmony;

    public void Init()
    {
        LoadSettings();
        harmony = new Harmony(HarmonyId);
        MethodInfo? m = AccessTools.Method(typeof(Store), "CreateItemFrame");
        if (m == null)
        {
            Log("[StoreCompact] Store.CreateItemFrame not found", Color.Red);
            return;
        }
        harmony.Patch(m,
            transpiler: new HarmonyMethod(typeof(Plugin), nameof(Transpiler)),
            postfix: new HarmonyMethod(typeof(Plugin), nameof(Postfix)));
        // блок «Предложения дня»: его высота = (товаров + 1) * GUI.yScale * 80 - та же высота строки
        MethodInfo? deals = AccessTools.Method(typeof(Store), "CreateDealsGroup");
        if (deals != null) { harmony.Patch(deals, transpiler: new HarmonyMethod(typeof(Plugin), nameof(DealsTranspiler))); }
        // ширина панелей магазина: MaxSize = GUI.xScale * 560 (на узких экранах 650) - на 21:9 панель тесная
        MethodInfo? ui = AccessTools.Method(typeof(Store), "CreateUI");
        if (ui != null) { harmony.Patch(ui, transpiler: new HarmonyMethod(typeof(Plugin), nameof(UITranspiler)), postfix: new HarmonyMethod(typeof(Plugin), nameof(UIPostfix))); }
        Log($"[StoreCompact] row {rowHeight}, name {nameShare}, small text {smallText}, panel {panelWidth}; constants replaced: {replaced}/6",
            replaced == 6 ? Color.Lime : Color.Red);
    }

    public void OnContentLoaded() { }

    public void Dispose()
    {
        harmony?.UnpatchSelf();
        harmony = null;
    }

    public static float RowHeight() => rowHeight;
    public static int PanelWidth() => panelWidth;

    private static readonly FieldInfo? CategoryContainerField = AccessTools.Field(typeof(Store), "categoryButtonContainer");
    private static readonly FieldInfo? CategoryButtonsField = AccessTools.Field(typeof(Store), "itemCategoryButtons");

    // кнопки категорий: меньше (categoryscale от ширины колонки) и по центру колонки - чуть отходят от края
    private static void UIPostfix(Store __instance)
    {
        try
        {
            if (CategoryContainerField?.GetValue(__instance) is not GUILayoutGroup col) { return; }
            col.ChildAnchor = Anchor.TopCenter;
            if (CategoryButtonsField?.GetValue(__instance) is System.Collections.IEnumerable buttons)
            {
                int w = (int)(col.Rect.Width * categoryScale);
                foreach (object o in buttons)
                {
                    if (o is GUIButton b) { b.RectTransform.NonScaledSize = new Point(w, w); }
                }
            }
            col.Recalculate();
        }
        catch (Exception e)
        {
            Log("[StoreCompact] category buttons: " + e.Message, Color.Yellow);
        }
    }

    private static IEnumerable<CodeInstruction> DealsTranspiler(IEnumerable<CodeInstruction> instructions)
    {
        MethodInfo rh = AccessTools.Method(typeof(Plugin), nameof(RowHeight));
        bool done = false;
        foreach (CodeInstruction i in instructions)
        {
            if (!done && i.opcode == OpCodes.Ldc_R4 && i.operand is float f && Math.Abs(f - 80f) < 0.001f)
            {
                var c = new CodeInstruction(OpCodes.Call, rh);
                c.labels.AddRange(i.labels);
                c.blocks.AddRange(i.blocks);
                done = true;
                replaced++;
                yield return c;
                continue;
            }
            yield return i;
        }
    }

    // колонка кнопок категорий - 0.08 ширины панели, кнопки квадратные по её ширине: в широкой панели
    // они раздувались. Держим колонку в прежних пикселях: 0.08 * 560 / panelWidth, список - остальное.
    public static float CategoryShare() => 0.08f * 560f / panelWidth;
    public static float ListShare() => 1f - CategoryShare();

    private static IEnumerable<CodeInstruction> UITranspiler(IEnumerable<CodeInstruction> instructions)
    {
        MethodInfo pw = AccessTools.Method(typeof(Plugin), nameof(PanelWidth));
        MethodInfo cs = AccessTools.Method(typeof(Plugin), nameof(CategoryShare));
        MethodInfo ls = AccessTools.Method(typeof(Plugin), nameof(ListShare));
        bool done = false, doneCat = false, doneList = false;
        foreach (CodeInstruction i in instructions)
        {
            if (!doneCat && i.opcode == OpCodes.Ldc_R4 && i.operand is float c8 && Math.Abs(c8 - 0.08f) < 0.00001f)
            {
                var c = new CodeInstruction(OpCodes.Call, cs);
                c.labels.AddRange(i.labels);
                c.blocks.AddRange(i.blocks);
                doneCat = true;
                replaced++;
                yield return c;
                continue;
            }
            if (doneCat && !doneList && i.opcode == OpCodes.Ldc_R4 && i.operand is float c92 && Math.Abs(c92 - 0.92f) < 0.00001f)
            {
                var c = new CodeInstruction(OpCodes.Call, ls);
                c.labels.AddRange(i.labels);
                c.blocks.AddRange(i.blocks);
                doneList = true;
                replaced++;
                yield return c;
                continue;
            }
            if (!done && i.opcode == OpCodes.Ldc_I4 && i.operand is int n && n == 560)
            {
                var c = new CodeInstruction(OpCodes.Call, pw);
                c.labels.AddRange(i.labels);
                c.blocks.AddRange(i.blocks);
                done = true;
                replaced++;
                yield return c;
                continue;
            }
            yield return i;
        }
    }
    public static float NameShare() => nameShare;

    private static IEnumerable<CodeInstruction> Transpiler(IEnumerable<CodeInstruction> instructions)
    {
        MethodInfo rh = AccessTools.Method(typeof(Plugin), nameof(RowHeight));
        MethodInfo ns = AccessTools.Method(typeof(Plugin), nameof(NameShare));
        bool doneRow = false, doneName = false;
        foreach (CodeInstruction i in instructions)
        {
            if (!doneRow && i.opcode == OpCodes.Ldc_R4 && i.operand is float f1 && Math.Abs(f1 - 80f) < 0.001f)
            {
                var c = new CodeInstruction(OpCodes.Call, rh);
                c.labels.AddRange(i.labels);
                c.blocks.AddRange(i.blocks);
                doneRow = true;
                replaced++;
                yield return c;
                continue;
            }
            if (!doneName && i.opcode == OpCodes.Ldc_R4 && i.operand is float f2 && Math.Abs(f2 - 0.635f) < 0.0001f)
            {
                var c = new CodeInstruction(OpCodes.Call, ns);
                c.labels.AddRange(i.labels);
                c.blocks.AddRange(i.blocks);
                doneName = true;
                replaced++;
                yield return c;
                continue;
            }
            yield return i;
        }
    }

    // подписи помельче (по меткам UserData, которые ставит сама игра)
    private static void Postfix(GUIComponent __result)
    {
        try
        {
            if (__result == null) { return; }
            if (__result.FindChild("quantitylabel", recursive: true) is GUITextBlock q) { q.TextScale = smallText; }
            if (__result.FindChild("owned", recursive: true) is GUITextBlock o) { o.TextScale = smallText; }
            if (__result.FindChild("name", recursive: true) is GUITextBlock n) { n.TextScale = nameText; }
            // старая (зачёркнутая) цена - вправо, под основной ценой (в игре по центру - в широкой колонке уезжала)
            if (__result.FindChild("undiscountedprice", recursive: true) is GUITextBlock up) { up.TextAlignment = Alignment.CenterRight; }
        }
        catch (Exception e)
        {
            Log("[StoreCompact] row error: " + e.Message, Color.Yellow);
        }
    }

    private static void LoadSettings()
    {
        try
        {
            string? dir = Path.GetDirectoryName(Assembly.GetExecutingAssembly().Location);
            if (string.IsNullOrEmpty(dir)) { return; }
            string file = Path.Combine(dir, "settings.txt");
            if (!File.Exists(file)) { return; }
            foreach (string line in File.ReadAllLines(file))
            {
                string[] kv = line.Split('=', 2);
                if (kv.Length != 2 || !float.TryParse(kv[1].Trim(), NumberStyles.Float, CultureInfo.InvariantCulture, out float v)) { continue; }
                switch (kv[0].Trim().ToLowerInvariant())
                {
                    case "rowheight": if (v >= 30 && v <= 120) { rowHeight = v; } break;
                    case "nameshare": if (v >= 0.4f && v <= 0.85f) { nameShare = v; } break;
                    case "smalltext": if (v >= 0.4f && v <= 1.2f) { smallText = v; } break;
                    case "nametext": if (v >= 0.4f && v <= 1.2f) { nameText = v; } break;
                    case "panelwidth": if (v >= 400 && v <= 1400) { panelWidth = (int)v; } break;
                    case "categoryscale": if (v >= 0.4f && v <= 1.2f) { categoryScale = v; } break;
                }
            }
        }
        catch (Exception e)
        {
            Log("[StoreCompact] settings.txt: " + e.Message, Color.Yellow);
        }
    }

    private static IDebugConsole? console;

    private static void Log(string msg, Color color)
    {
        console ??= PluginServiceProvider.GetService<IDebugConsole>();
        console.NewMessage(msg, color);
    }
}
