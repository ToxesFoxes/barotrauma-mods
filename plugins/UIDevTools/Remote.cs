using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Reflection;
using System.Text.Json;
using System.Threading;
using Barotrauma;
using HarmonyLib;
using Microsoft.Xna.Framework;
using Microsoft.Xna.Framework.Input;

namespace UIDevTools;

/// <summary>
/// Управление игрой из браузерного редактора: виртуальные мышь и клавиатура.
/// Пока режим активен (браузер шлёт события или пульс не реже раза в 1.5 с):
///  - GameMain.WindowActive считается true, иначе PlayerInput не читает ввод без фокуса;
///  - после PlayerInput.Update подменяем состояние мыши и клавиатуры на виртуальное;
///  - текст и спецклавиши отдаём текущему полю ввода так же, как это делает KeyboardDispatcher.
/// Каждое нажатие/отпускание применяется в своём кадре, иначе игра не увидит «клик».
/// </summary>
public static class Remote
{
    private sealed class Ev
    {
        public string T = "";
        public int X, Y, B, D;
        public bool Dbl, Ctrl, Shift, Alt;
        public string Code = "", Key = "";
    }

    private static readonly ConcurrentQueue<Ev> queue = new();
    private static long lastBeat;
    public static bool Active => Environment.TickCount64 - Interlocked.Read(ref lastBeat) < 1500;

    // виртуальное состояние (только главный поток)
    private static int vx, vy, wheel;
    private static ButtonState left, right, middle;
    private static readonly HashSet<Keys> keys = new();
    private static readonly List<Keys> releaseNextFrame = new();
    private static bool wasActive, pendingDoubleClick;

    private static readonly FieldInfo? fMouse = AccessTools.Field(typeof(PlayerInput), "mouseState");
    private static readonly FieldInfo? fLatest = AccessTools.Field(typeof(PlayerInput), "latestMouseState");
    private static readonly FieldInfo? fKeyboard = AccessTools.Field(typeof(PlayerInput), "keyboardState");
    private static readonly FieldInfo? fDouble = AccessTools.Field(typeof(PlayerInput), "primaryDoubleClicked");

    public static void Patch(Harmony h)
    {
        h.Patch(AccessTools.PropertyGetter(typeof(GameMain), nameof(GameMain.WindowActive)),
            prefix: new HarmonyMethod(typeof(Remote), nameof(WindowActivePrefix)));
        h.Patch(AccessTools.Method(typeof(PlayerInput), nameof(PlayerInput.Update)),
            postfix: new HarmonyMethod(typeof(Remote), nameof(PlayerInputUpdatePostfix)));
    }

    private static bool WindowActivePrefix(ref bool __result)
    {
        if (!Active) { return true; }
        __result = true;
        return false;
    }

    // ------------------------------------------------------------------ приём из HTTP-потока

    public static void Receive(JsonElement req)
    {
        Interlocked.Exchange(ref lastBeat, Environment.TickCount64);
        if (!req.TryGetProperty("events", out var arr) || arr.ValueKind != JsonValueKind.Array) { return; }
        foreach (var e in arr.EnumerateArray())
        {
            var ev = new Ev { T = Str(e, "t") };
            ev.X = Int(e, "x"); ev.Y = Int(e, "y"); ev.B = Int(e, "b"); ev.D = Int(e, "d");
            ev.Dbl = Bool(e, "dbl"); ev.Ctrl = Bool(e, "ctrl"); ev.Shift = Bool(e, "shift"); ev.Alt = Bool(e, "alt");
            ev.Code = Str(e, "code"); ev.Key = Str(e, "key");
            queue.Enqueue(ev);
        }
    }

    public static void Stop() => Interlocked.Exchange(ref lastBeat, 0);

    private static string Str(JsonElement e, string n) => e.TryGetProperty(n, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() ?? "" : "";
    private static int Int(JsonElement e, string n) => e.TryGetProperty(n, out var v) && v.ValueKind == JsonValueKind.Number ? (int)Math.Round(v.GetDouble()) : 0;
    private static bool Bool(JsonElement e, string n) => e.TryGetProperty(n, out var v) && v.ValueKind == JsonValueKind.True;

    // ------------------------------------------------------------------ применение в кадре

    private static void PlayerInputUpdatePostfix()
    {
        bool active = Active;
        if (!active)
        {
            if (wasActive) { ResetVirtual(); }
            wasActive = false;
            return;
        }
        if (!wasActive) { vx = (int)PlayerInput.MousePosition.X; vy = (int)PlayerInput.MousePosition.Y; }
        wasActive = true;

        foreach (var k in releaseNextFrame) { keys.Remove(k); }
        releaseNextFrame.Clear();

        bool justReleasedDouble = false;
        // события до первого перехода кнопки/клавиши - в этом кадре, остальные - в следующих
        while (queue.TryPeek(out var ev))
        {
            bool transition = ev.T is "down" or "up" or "kd" or "ku";
            if (transition && TransitionAppliedThisFrame) { break; }
            queue.TryDequeue(out _);
            switch (ev.T)
            {
                case "move": vx = ev.X; vy = ev.Y; break;
                case "wheel": wheel += ev.D; break;
                case "down":
                    vx = ev.X; vy = ev.Y;
                    SetButton(ev.B, ButtonState.Pressed);
                    if (ev.B == 0 && ev.Dbl) { pendingDoubleClick = true; }
                    break;
                case "up":
                    vx = ev.X; vy = ev.Y;
                    if (ev.B == 0 && pendingDoubleClick) { justReleasedDouble = true; pendingDoubleClick = false; }
                    SetButton(ev.B, ButtonState.Released);
                    break;
                case "kd": KeyDown(ev); break;
                case "ku": if (MapKey(ev.Code) is Keys ku) { keys.Remove(ku); } break;
            }
            if (transition) { TransitionAppliedThisFrame = true; }
        }
        TransitionAppliedThisFrame = false;

        var ms = new MouseState(vx, vy, wheel, left, middle, right, ButtonState.Released, ButtonState.Released);
        fMouse?.SetValue(null, ms);
        fLatest?.SetValue(null, ms);
        fKeyboard?.SetValue(null, new KeyboardState(new List<Keys>(keys).ToArray()));
        if (justReleasedDouble) { fDouble?.SetValue(null, true); }
    }

    private static bool TransitionAppliedThisFrame;

    private static void SetButton(int b, ButtonState s)
    {
        switch (b)
        {
            case 0: left = s; break;
            case 1: middle = s; break;
            case 2: right = s; break;
        }
    }

    private static void ResetVirtual()
    {
        left = right = middle = ButtonState.Released;
        keys.Clear();
        releaseNextFrame.Clear();
        while (queue.TryDequeue(out _)) { }
    }

    private static void KeyDown(Ev ev)
    {
        Keys? k = MapKey(ev.Code);
        if (k is Keys key)
        {
            keys.Add(key);
            if (ev.Ctrl) { keys.Add(Keys.LeftControl); releaseNextFrame.Add(Keys.LeftControl); }
            if (ev.Shift) { keys.Add(Keys.LeftShift); releaseNextFrame.Add(Keys.LeftShift); }
        }

        var sub = GUI.KeyboardDispatcher?.Subscriber;
        if (sub == null) { return; }
        // как KeyboardDispatcher: спецклавиша, затем управляющий символ или текст
        if (k is Keys sk) { sub.ReceiveSpecialInput(sk); }
        char? command = ev.Code switch
        {
            "Backspace" => '\b',
            "Enter" or "NumpadEnter" => '\r',
            "Tab" => '\t',
            _ => null
        };
        if (ev.Ctrl && ev.Key.Length == 1 && char.IsLetter(ev.Key[0]))
        {
            char c = char.ToLowerInvariant(ev.Key[0]);
            if (c >= 'a' && c <= 'z') { command = (char)(c - 'a' + 1); }   // Ctrl+A/C/V/X/Z
        }
        if (command is char cmd) { sub.ReceiveCommandInput(cmd); }
        else if (!ev.Ctrl && !ev.Alt && ev.Key.Length == 1) { sub.ReceiveTextInput(ev.Key[0]); }
    }

    /// <summary>KeyboardEvent.code браузера -> Keys MonoGame.</summary>
    private static Keys? MapKey(string code)
    {
        if (string.IsNullOrEmpty(code)) { return null; }
        if (code.StartsWith("Key") && code.Length == 4) { return Enum.TryParse(code.Substring(3), out Keys k) ? k : null; }
        if (code.StartsWith("Digit") && code.Length == 6) { return Enum.TryParse("D" + code[5], out Keys k) ? k : null; }
        if (code.StartsWith("Numpad") && code.Length == 7 && char.IsDigit(code[6])) { return Enum.TryParse("NumPad" + code[6], out Keys k) ? k : null; }
        if (code.Length >= 2 && code[0] == 'F' && int.TryParse(code.Substring(1), out int f) && f >= 1 && f <= 24) { return Enum.TryParse(code, out Keys k) ? k : null; }
        return code switch
        {
            "ArrowLeft" => Keys.Left, "ArrowRight" => Keys.Right, "ArrowUp" => Keys.Up, "ArrowDown" => Keys.Down,
            "Space" => Keys.Space, "Enter" or "NumpadEnter" => Keys.Enter, "Escape" => Keys.Escape,
            "Backspace" => Keys.Back, "Tab" => Keys.Tab, "Delete" => Keys.Delete, "Insert" => Keys.Insert,
            "Home" => Keys.Home, "End" => Keys.End, "PageUp" => Keys.PageUp, "PageDown" => Keys.PageDown,
            "ShiftLeft" => Keys.LeftShift, "ShiftRight" => Keys.RightShift,
            "ControlLeft" => Keys.LeftControl, "ControlRight" => Keys.RightControl,
            "AltLeft" => Keys.LeftAlt, "AltRight" => Keys.RightAlt,
            "Minus" => Keys.OemMinus, "Equal" => Keys.OemPlus, "Comma" => Keys.OemComma, "Period" => Keys.OemPeriod,
            "Slash" => Keys.OemQuestion, "Semicolon" => Keys.OemSemicolon, "Quote" => Keys.OemQuotes,
            "BracketLeft" => Keys.OemOpenBrackets, "BracketRight" => Keys.OemCloseBrackets, "Backslash" => Keys.OemPipe,
            "Backquote" => Keys.OemTilde, "CapsLock" => Keys.CapsLock,
            _ => null
        };
    }
}
