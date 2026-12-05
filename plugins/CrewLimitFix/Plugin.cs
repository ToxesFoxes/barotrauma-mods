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

namespace CrewLimitFix;

/// <summary>
/// Снимает лимит экипажа 16 в окне найма (HRManagerUI).
/// CrewManager.MaxCrewSize = 16 - константа: компилятор вписал число 16 прямо в код окна найма
/// (счётчик «команда X / 16», кнопка «Нанять», ActiveServiceFull). Поэтому патчим IL: в методах
/// HRManagerUI и его вложенных (лямбды), которые считают команду (вызывают GetCharacterInfos),
/// заменяем 16 на новый лимит. Методы без подсчёта команды (например, запись сетевого сообщения
/// с байтом 16) не трогаем. Сейв не меняется: это только проверка в интерфейсе.
/// Новый лимит - в max.txt рядом с DLL (по умолчанию 64).
/// </summary>
public sealed class Plugin : IBarotraumaPlugin
{
    private const string HarmonyId = "toxesfoxes.crewlimitfix";
    private const int VanillaMax = 16;
    private static int newMax = 64;
    private Harmony? harmony;

    public void Init()
    {
        LoadMax();
        harmony = new Harmony(HarmonyId);
        MethodInfo? countCall = AccessTools.Method(typeof(CrewManager), nameof(CrewManager.GetCharacterInfos));
        var transpiler = new HarmonyMethod(typeof(Plugin), nameof(Transpiler));
        int patched = 0;
        var names = new List<string>();
        foreach (Type t in TypeAndNested(typeof(HRManagerUI)))
        {
            foreach (MethodInfo m in t.GetMethods(BindingFlags.Instance | BindingFlags.Static | BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.DeclaredOnly))
            {
                if (m.IsAbstract || m.ContainsGenericParameters || m.GetMethodBody() == null) { continue; }
                // SendCrewState пишет в сеть байт-код сообщения 16 - это не лимит, не трогать
                if (m.Name.Contains("SendCrewState") || m.Name.Contains("Write") || m.Name.Contains("Read")) { continue; }
                try
                {
                    List<CodeInstruction> il = PatchProcessor.GetOriginalInstructions(m);
                    bool counts = countCall != null && il.Any(i => (i.opcode == OpCodes.Call || i.opcode == OpCodes.Callvirt) && Equals(i.operand, countCall));
                    if (!counts || !il.Any(IsSixteen)) { continue; }
                    harmony.Patch(m, transpiler: transpiler);
                    patched++;
                    names.Add(m.Name);
                }
                catch (Exception e)
                {
                    Log($"[CrewLimitFix] skip {t.Name}.{m.Name}: {e.Message}", Color.Yellow);
                }
            }
        }
        Log($"[CrewLimitFix] crew limit {VanillaMax} -> {newMax}, patched {patched} method(s): {string.Join(", ", names)}",
            patched > 0 ? Color.Lime : Color.Red);
    }

    public void OnContentLoaded() { }

    public void Dispose()
    {
        harmony?.UnpatchSelf();
        harmony = null;
    }

    private static bool IsSixteen(CodeInstruction i)
    {
        if (i.opcode == OpCodes.Ldc_I4_S && i.operand is sbyte sb) { return sb == VanillaMax; }
        if (i.opcode == OpCodes.Ldc_I4 && i.operand is int n) { return n == VanillaMax; }
        return false;
    }

    private static IEnumerable<CodeInstruction> Transpiler(IEnumerable<CodeInstruction> instructions)
    {
        foreach (CodeInstruction i in instructions)
        {
            if (IsSixteen(i))
            {
                var repl = new CodeInstruction(OpCodes.Ldc_I4, newMax);
                repl.labels.AddRange(i.labels);
                repl.blocks.AddRange(i.blocks);
                yield return repl;
            }
            else
            {
                yield return i;
            }
        }
    }

    private static IEnumerable<Type> TypeAndNested(Type t)
    {
        yield return t;
        foreach (Type n in t.GetNestedTypes(BindingFlags.Public | BindingFlags.NonPublic))
        {
            foreach (Type x in TypeAndNested(n)) { yield return x; }
        }
    }

    private static void LoadMax()
    {
        try
        {
            string? dir = Path.GetDirectoryName(Assembly.GetExecutingAssembly().Location);
            if (string.IsNullOrEmpty(dir)) { return; }
            string file = Path.Combine(dir, "max.txt");
            if (File.Exists(file)
                && int.TryParse(File.ReadAllText(file).Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out int v)
                && v > VanillaMax && v <= 1000)
            {
                newMax = v;
            }
        }
        catch (Exception e)
        {
            Log("[CrewLimitFix] max.txt: " + e.Message, Color.Yellow);
        }
    }

    private static IDebugConsole? console;

    private static void Log(string msg, Color color)
    {
        console ??= PluginServiceProvider.GetService<IDebugConsole>();
        console.NewMessage(msg, color);
    }
}
