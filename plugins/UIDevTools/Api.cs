using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json;
using Barotrauma;
using Microsoft.Xna.Framework;

namespace UIDevTools;

/// <summary>Ответы API браузерного редактора. Все методы вызываются в главном потоке игры.</summary>
public static class Api
{
    private static readonly JsonWriterOptions wopts = new() { Indented = false };

    // ------------------------------------------------------------------ дерево

    public static byte[] State(long knownVersion)
    {
        var roots = Inspector.Roots();
        var order = new Dictionary<GUIComponent, int>();
        var list = Inspector.UpdateList();
        for (int i = 0; i < list.Count; i++) { if (list[i] != null) { order[list[i]] = i; } }

        using var ms = new MemoryStream();
        using (var w = new Utf8JsonWriter(ms, wopts))
        {
            w.WriteStartArray();
            foreach (var r in roots) { WriteNode(w, r, order, false); }
            w.WriteEndArray();
        }
        byte[] tree = ms.ToArray();
        long version = Hash(tree) ^ ((long)GameMain.GraphicsWidth << 40) ^ ((long)GameMain.GraphicsHeight << 20);

        int sel = Inspector.Selected is GUIComponent s ? Server.IdOf(s) : 0;
        using var outMs = new MemoryStream();
        using (var w = new Utf8JsonWriter(outMs, wopts))
        {
            w.WriteStartObject();
            w.WriteNumber("v", version);
            w.WriteNumber("sel", sel);
            w.WriteString("screen", Store.ScreenName());
            w.WriteNumber("w", GameMain.GraphicsWidth);
            w.WriteNumber("h", GameMain.GraphicsHeight);
            w.WriteNumber("edits", Store.Edits.Count);
            w.WriteString("lang", Lang.Current);
            w.WriteString("mode", Server.Mode);
            if (version == knownVersion) { w.WriteBoolean("same", true); }
            else
            {
                w.WritePropertyName("tree");
                w.WriteRawValue(tree, skipInputValidation: true);
            }
            w.WriteEndObject();
        }
        return outMs.ToArray();
    }

    private static void WriteNode(Utf8JsonWriter w, GUIComponent c, Dictionary<GUIComponent, int> order, bool parentIsLayout)
    {
        w.WriteStartObject();
        w.WriteNumber("i", Server.IdOf(c));
        w.WriteString("t", c.GetType().Name);
        string? ud = Store.UserDataKey(c);
        if (ud != null) { w.WriteString("u", ud); }
        else if (c.UserData != null) { w.WriteString("ut", c.UserData.GetType().Name); }
        if (c is GUITextBlock tb)
        {
            string t = tb.Text?.SanitizedValue ?? "";
            if (t.Length > 0) { w.WriteString("s", t.Length > 40 ? t.Substring(0, 40) : t); }
        }
        var r = c.Rect;
        w.WriteStartArray("r");
        w.WriteNumberValue(r.X); w.WriteNumberValue(r.Y); w.WriteNumberValue(r.Width); w.WriteNumberValue(r.Height);
        w.WriteEndArray();
        if (order.TryGetValue(c, out int o)) { w.WriteNumber("o", o); }
        if (parentIsLayout) { w.WriteBoolean("lg", true); }
        if (c is GUIListBox) { w.WriteBoolean("clip", true); }
        if (Store.IsBound(c)) { w.WriteBoolean("e", true); }
        if (Added.IsAdded(c)) { w.WriteBoolean("add", true); }
        if (c.IgnoreLayoutGroups) { w.WriteBoolean("ilg", true); }
        // padding (есть только у текста и списка)
        Vector4? pad = c switch { GUITextBlock ptb => ptb.Padding, GUIListBox plb => plb.Padding, _ => null };
        if (pad is Vector4 p && p != Vector4.Zero)
        {
            w.WriteStartArray("pad");
            w.WriteNumberValue(p.X); w.WriteNumberValue(p.Y); w.WriteNumberValue(p.Z); w.WriteNumberValue(p.W);
            w.WriteEndArray();
        }
        // раскладка (аналог flex): направление, растяжение, промежуток в px, выравнивание детей
        if (c is GUILayoutGroup lg)
        {
            w.WriteStartObject("lay");
            w.WriteBoolean("h", lg.IsHorizontal);
            w.WriteBoolean("st", lg.Stretch);
            int size = lg.IsHorizontal ? c.Rect.Width : c.Rect.Height;
            w.WriteNumber("gap", Math.Round(lg.AbsoluteSpacing + lg.RelativeSpacing * size, 1));
            w.WriteString("ca", lg.ChildAnchor.ToString());
            w.WriteEndObject();
        }

        if (!c.Visible)
        {
            w.WriteBoolean("hid", true);
            if (c.CountChildren > 0) { w.WriteNumber("n", c.CountChildren); }
        }
        else if (c.CountChildren > 0)
        {
            bool isLayout = c is GUILayoutGroup;
            w.WriteStartArray("c");
            foreach (var child in c.Children)
            {
                if (child != null && !Inspector.IsOurs(child)) { WriteNode(w, child, order, isLayout); }
            }
            w.WriteEndArray();
        }
        w.WriteEndObject();
    }

    private static long Hash(byte[] data)
    {
        ulong h = 14695981039346656037UL;
        foreach (byte b in data) { h = (h ^ b) * 1099511628211UL; }
        return (long)(h & 0x7FFFFFFFFFFFUL); // влезает в double JS без потерь
    }

    // ------------------------------------------------------------------ свойства

    public static byte[] Props(int id)
    {
        var c = Server.ById(id) ?? throw new Exception("element is gone (re-select)");
        var edit = Store.Find(c);
        using var ms = new MemoryStream();
        using (var w = new Utf8JsonWriter(ms, wopts))
        {
            w.WriteStartObject();
            w.WriteNumber("id", id);
            w.WriteString("type", c.GetType().Name);
            w.WriteString("label", Inspector.Label(c, false));
            w.WriteString("path", Store.PathOf(c));
            var r = c.Rect;
            w.WriteStartArray("rect");
            w.WriteNumberValue(r.X); w.WriteNumberValue(r.Y); w.WriteNumberValue(r.Width); w.WriteNumberValue(r.Height);
            w.WriteEndArray();
            var pr = c.RectTransform.ParentRect;
            w.WriteStartArray("parentRect");
            w.WriteNumberValue(pr.X); w.WriteNumberValue(pr.Y); w.WriteNumberValue(pr.Width); w.WriteNumberValue(pr.Height);
            w.WriteEndArray();
            w.WriteBoolean("inLayout", c.Parent is GUILayoutGroup && !c.IgnoreLayoutGroups);
            w.WriteBoolean("added", Added.IsAdded(c));
            w.WriteBoolean("edited", edit != null);
            w.WriteStartArray("props");
            foreach (var p in UIDevTools.Props.All)
            {
                if (!p.AppliesTo(c)) { continue; }
                w.WriteStartObject();
                w.WriteString("n", p.Name);
                w.WriteString("g", p.Group);
                w.WriteString("k", p.Kind switch { PropKind.Bool => "bool", PropKind.Enum => "enum", PropKind.Font => "font", PropKind.Text => "text", _ => "num" });
                w.WriteNumber("c", p.Count);
                w.WriteBoolean("int", p.IsInt);
                w.WriteNumber("step", p.Step);
                w.WriteString("val", p.Format(p.Get(c)));
                if (edit != null && edit.Props.TryGetValue(p.Name, out var pe)) { w.WriteString("from", pe.From); }
                if (p.Kind == PropKind.Enum)
                {
                    w.WriteStartArray("opts");
                    foreach (var v in Enum.GetNames(p.EnumType!)) { w.WriteStringValue(v); }
                    w.WriteEndArray();
                }
                else if (p.Kind == PropKind.Font)
                {
                    w.WriteStartArray("opts");
                    foreach (var f in UIDevTools.Props.AllFonts()) { w.WriteStringValue(UIDevTools.Props.FontName(f)); }
                    w.WriteEndArray();
                }
                w.WriteEndObject();
            }
            w.WriteEndArray();
            w.WriteEndObject();
        }
        return ms.ToArray();
    }

    public static byte[] Set(int id, string prop, string value)
    {
        var c = Server.ById(id) ?? throw new Exception("element is gone (re-select)");
        var p = UIDevTools.Props.ByName(prop) ?? throw new Exception("unknown property " + prop);
        if (!p.AppliesTo(c)) { throw new Exception(prop + " does not apply to " + c.GetType().Name); }
        if (!p.TryParse(value, p.Get(c), out object v)) { throw new Exception($"bad value '{value}' for {prop}"); }
        Store.Apply(c, p, v);
        return Props(id);
    }

    public static byte[] Revert(int id)
    {
        var c = Server.ById(id) ?? throw new Exception("element is gone (re-select)");
        Store.Revert(c);
        return Props(id);
    }

    /// <summary>
    /// Ставит элементу желаемый прямоугольник в пикселях экрана: размер - через RelativeSize
    /// (или MinSize/MaxSize, если размер по оси зафиксирован), положение - через AbsoluteOffset.
    /// </summary>
    public static byte[] SetRect(int id, int x, int y, int width, int height)
    {
        var c = Server.ById(id) ?? throw new Exception("element is gone (re-select)");
        var rt = c.RectTransform;
        var cur = c.Rect;
        var pRelSize = UIDevTools.Props.ByName("RelativeSize")!;
        var pMin = UIDevTools.Props.ByName("MinSize")!;
        var pMax = UIDevTools.Props.ByName("MaxSize")!;
        var pOff = UIDevTools.Props.ByName("AbsoluteOffset")!;

        width = Math.Max(1, width);
        height = Math.Max(1, height);

        if (width != cur.Width || height != cur.Height)
        {
            var parent = rt.ParentRect;
            Vector2 rel = rt.RelativeSize;
            Point min = rt.MinSize, max = rt.MaxSize;
            float sx = Math.Max(0.0001f, rt.Scale.X), sy = Math.Max(0.0001f, rt.Scale.Y);
            int nw = (int)Math.Round(width / sx), nh = (int)Math.Round(height / sy);

            if (width != cur.Width)
            {
                if (min.X == max.X && max.X != int.MaxValue) { min.X = max.X = nw; }
                else
                {
                    if (parent.Width > 0) { rel.X = (float)Math.Round((float)width / parent.Width, 4); }
                    if (min.X > nw) { min.X = nw; }
                    if (max.X < nw) { max.X = nw; }
                }
            }
            if (height != cur.Height)
            {
                if (min.Y == max.Y && max.Y != int.MaxValue) { min.Y = max.Y = nh; }
                else
                {
                    if (parent.Height > 0) { rel.Y = (float)Math.Round((float)height / parent.Height, 4); }
                    if (min.Y > nh) { min.Y = nh; }
                    if (max.Y < nh) { max.Y = nh; }
                }
            }
            if (min != rt.MinSize) { Store.Apply(c, pMin, min); }
            if (max != rt.MaxSize) { Store.Apply(c, pMax, max); }
            if (rel != rt.RelativeSize) { Store.Apply(c, pRelSize, rel); }
        }

        bool inLayout = c.Parent is GUILayoutGroup && !c.IgnoreLayoutGroups;
        if (!inLayout)
        {
            var now = c.Rect;
            int dx = x - now.X, dy = y - now.Y;
            if (dx != 0 || dy != 0)
            {
                Point d = RectTransform.ConvertOffsetRelativeToAnchor(new Point(dx, dy), rt.Anchor);
                Store.Apply(c, pOff, rt.AbsoluteOffset + d);
            }
        }
        return Props(id);
    }
}
