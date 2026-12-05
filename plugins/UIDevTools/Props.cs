using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using Barotrauma;
using Microsoft.Xna.Framework;

namespace UIDevTools;

public enum PropKind { Numeric, Bool, Enum, Font, Text }

/// <summary>Редактируемое свойство элемента интерфейса.</summary>
public sealed class Prop
{
    public string Name = "";
    public string Group = "";
    public PropKind Kind;
    /// <summary>Для Numeric: число компонент (1 - число, 2 - Vector2/Point, 4 - Color/Vector4).</summary>
    public int Count = 1;
    public bool IsInt;
    public float Step = 1f;
    public Type? EnumType;
    public Func<GUIComponent, bool> AppliesTo = _ => true;
    public Func<GUIComponent, object> Get = _ => 0;
    public Action<GUIComponent, object> Set = (_, _) => { };
    /// <summary>Как записать присваивание в C# (переменная c - сам элемент).</summary>
    public Func<object, string> CSharp = _ => "";

    // ------------------------------------------------ значения <-> массив чисел

    public float[] ToFloats(object v) => v switch
    {
        float f => new[] { f },
        int i => new[] { (float)i },
        Vector2 a => new[] { a.X, a.Y },
        Point p => new[] { (float)p.X, (float)p.Y },
        Color c => new[] { (float)c.R, c.G, c.B, c.A },
        Vector4 q => new[] { q.X, q.Y, q.Z, q.W },
        _ => new float[Count]
    };

    public object FromFloats(float[] f, object sample) => sample switch
    {
        float => f[0],
        int => I(f[0]),
        Vector2 => new Vector2(f[0], f[1]),
        Point => new Point(I(f[0]), I(f[1])),
        Color => new Color(B(f[0]), B(f[1]), B(f[2]), B(f[3])),
        Vector4 => new Vector4(f[0], f[1], f[2], f[3]),
        _ => sample
    };

    private static int B(float x) => Math.Clamp((int)Math.Round(x), 0, 255);

    /// <summary>float -> int без переполнения: «без ограничения» в игре - int.MaxValue, во float он округляется вверх.</summary>
    private static int I(float x) => x >= int.MaxValue ? int.MaxValue : x <= int.MinValue ? int.MinValue : (int)Math.Round(x);

    // ------------------------------------------------ строковое представление для JSON

    public string Format(object v)
    {
        switch (Kind)
        {
            case PropKind.Bool: return (bool)v ? "true" : "false";
            case PropKind.Enum: return v.ToString() ?? "";
            case PropKind.Font: return Props.FontName(v as GUIFont);
            case PropKind.Text: return v as string ?? "";
            default:
                return string.Join(",", ToFloats(v).Select(x => FormatNum(x, IsInt)));
        }
    }

    public static string FormatNum(float x, bool isInt) =>
        isInt ? (x >= int.MaxValue ? "2147483647" : x <= int.MinValue ? "-2147483648" : ((long)Math.Round(x)).ToString(CultureInfo.InvariantCulture))
              : Math.Round(x, 4).ToString("0.####", CultureInfo.InvariantCulture);

    public bool TryParse(string s, object sample, out object value)
    {
        value = sample;
        try
        {
            switch (Kind)
            {
                case PropKind.Bool:
                    value = s.Trim().Equals("true", StringComparison.OrdinalIgnoreCase);
                    return true;
                case PropKind.Enum:
                    value = Enum.Parse(EnumType!, s.Trim(), true);
                    return true;
                case PropKind.Text:
                    value = s;
                    return true;
                case PropKind.Font:
                    GUIFont? font = Props.FontByName(s.Trim());
                    if (font == null) { return false; }
                    value = font;
                    return true;
                default:
                    var parts = s.Split(',');
                    if (parts.Length != Count) { return false; }
                    var f = new float[Count];
                    for (int i = 0; i < Count; i++)
                    {
                        if (!float.TryParse(parts[i].Trim(), NumberStyles.Float, CultureInfo.InvariantCulture, out f[i])) { return false; }
                    }
                    value = FromFloats(f, sample);
                    return true;
            }
        }
        catch { return false; }
    }
}

public static class Props
{
    public static readonly List<Prop> All = new();

    public static string FontName(GUIFont? font) => font == null ? "null" : font.Identifier.ToString();

    public static GUIFont? FontByName(string name)
    {
        return AllFonts().FirstOrDefault(f => f.Identifier.ToString().Equals(name, StringComparison.OrdinalIgnoreCase));
    }

    private static List<GUIFont>? fonts;
    /// <summary>Шрифты из статических полей GUIStyle (GUIStyle.Fonts не трогаем: ImmutableDictionary 9.0 конфликтует с net8 при сборке).</summary>
    public static List<GUIFont> AllFonts() => fonts ??= typeof(GUIStyle)
        .GetFields(System.Reflection.BindingFlags.Public | System.Reflection.BindingFlags.Static)
        .Where(f => f.FieldType == typeof(GUIFont))
        .Select(f => f.GetValue(null) as GUIFont)
        .Where(f => f != null)
        .Cast<GUIFont>()
        .ToList();

    private static string F(float x) => Prop.FormatNum(x, false) + "f";
    private static string V2(object v) { var a = (Vector2)v; return $"new Vector2({F(a.X)}, {F(a.Y)})"; }
    private static string Pt(object v) { var p = (Point)v; return $"new Point({p.X}, {p.Y})"; }
    private static string Col(object v) { var c = (Color)v; return $"new Color({c.R}, {c.G}, {c.B}, {c.A})"; }

    static Props()
    {
        // ---------------- RectTransform
        AddRt("RelativeSize", 2, false, 0.01f, c => c.RectTransform.RelativeSize, (c, v) => c.RectTransform.RelativeSize = (Vector2)v, V2);
        AddRt("RelativeOffset", 2, false, 0.01f, c => c.RectTransform.RelativeOffset, (c, v) => c.RectTransform.RelativeOffset = (Vector2)v, V2);
        AddRt("AbsoluteOffset", 2, true, 1, c => c.RectTransform.AbsoluteOffset, (c, v) => c.RectTransform.AbsoluteOffset = (Point)v, Pt);
        AddRt("ScreenSpaceOffset", 2, true, 1, c => c.RectTransform.ScreenSpaceOffset, (c, v) => c.RectTransform.ScreenSpaceOffset = (Point)v, Pt);
        AddRt("NonScaledSize", 2, true, 1, c => c.RectTransform.NonScaledSize, (c, v) => c.RectTransform.NonScaledSize = (Point)v, Pt);
        AddRt("MinSize", 2, true, 1, c => c.RectTransform.MinSize, (c, v) => c.RectTransform.MinSize = (Point)v, Pt);
        AddRt("MaxSize", 2, true, 1, c => c.RectTransform.MaxSize, (c, v) => c.RectTransform.MaxSize = (Point)v, Pt);
        All.Add(new Prop
        {
            Name = "Anchor", Group = "RectTransform", Kind = PropKind.Enum, EnumType = typeof(Anchor),
            Get = c => c.RectTransform.Anchor, Set = (c, v) => c.RectTransform.Anchor = (Anchor)v,
            CSharp = v => $"c.RectTransform.Anchor = Anchor.{v};"
        });
        All.Add(new Prop
        {
            Name = "Pivot", Group = "RectTransform", Kind = PropKind.Enum, EnumType = typeof(Pivot),
            Get = c => c.RectTransform.Pivot, Set = (c, v) => c.RectTransform.Pivot = (Pivot)v,
            CSharp = v => $"c.RectTransform.Pivot = Pivot.{v};"
        });

        // ---------------- GUIComponent
        All.Add(new Prop
        {
            Name = "Visible", Group = "GUIComponent", Kind = PropKind.Bool,
            Get = c => c.Visible, Set = (c, v) => c.Visible = (bool)v,
            CSharp = v => $"c.Visible = {((bool)v ? "true" : "false")};"
        });
        All.Add(new Prop
        {
            Name = "IgnoreLayoutGroups", Group = "GUIComponent", Kind = PropKind.Bool,
            Get = c => c.IgnoreLayoutGroups, Set = (c, v) => c.IgnoreLayoutGroups = (bool)v,
            CSharp = v => $"c.IgnoreLayoutGroups = {((bool)v ? "true" : "false")};"
        });
        All.Add(new Prop
        {
            Name = "Color", Group = "GUIComponent", Kind = PropKind.Numeric, Count = 4, IsInt = true, Step = 5,
            Get = c => c.Color, Set = (c, v) => c.Color = (Color)v,
            CSharp = v => $"c.Color = {Col(v)};"
        });

        // ---------------- GUITextBlock
        All.Add(new Prop
        {
            Name = "TextScale", Group = "GUITextBlock", Kind = PropKind.Numeric, Step = 0.05f,
            AppliesTo = c => c is GUITextBlock,
            Get = c => ((GUITextBlock)c).TextScale, Set = (c, v) => ((GUITextBlock)c).TextScale = (float)v,
            CSharp = v => $"((GUITextBlock)c).TextScale = {F((float)v)};"
        });
        All.Add(new Prop
        {
            Name = "Font", Group = "GUITextBlock", Kind = PropKind.Font,
            AppliesTo = c => c is GUITextBlock,
            Get = c => ((GUITextBlock)c).Font, Set = (c, v) => ((GUITextBlock)c).Font = (GUIFont)v,
            CSharp = v => $"((GUITextBlock)c).Font = GUIStyle.{FontName(v as GUIFont)};"
        });
        All.Add(new Prop
        {
            Name = "TextAlignment", Group = "GUITextBlock", Kind = PropKind.Enum, EnumType = typeof(Alignment),
            AppliesTo = c => c is GUITextBlock,
            Get = c => ((GUITextBlock)c).TextAlignment, Set = (c, v) => ((GUITextBlock)c).TextAlignment = (Alignment)v,
            CSharp = v => $"((GUITextBlock)c).TextAlignment = Alignment.{v};"
        });
        All.Add(new Prop
        {
            Name = "TextColor", Group = "GUITextBlock", Kind = PropKind.Numeric, Count = 4, IsInt = true, Step = 5,
            AppliesTo = c => c is GUITextBlock,
            Get = c => ((GUITextBlock)c).TextColor, Set = (c, v) => ((GUITextBlock)c).TextColor = (Color)v,
            CSharp = v => $"((GUITextBlock)c).TextColor = {Col(v)};"
        });
        All.Add(new Prop
        {
            Name = "Padding", Group = "GUITextBlock", Kind = PropKind.Numeric, Count = 4, Step = 1,
            AppliesTo = c => c is GUITextBlock,
            Get = c => ((GUITextBlock)c).Padding, Set = (c, v) => ((GUITextBlock)c).Padding = (Vector4)v,
            CSharp = v => { var q = (Vector4)v; return $"((GUITextBlock)c).Padding = new Vector4({F(q.X)}, {F(q.Y)}, {F(q.Z)}, {F(q.W)});"; }
        });

        // ---------------- текст (у всех элементов с надписью)
        All.Add(new Prop
        {
            Name = "Text", Group = "Текст", Kind = PropKind.Text,
            AppliesTo = c => c is GUITextBlock or GUIButton or GUITextBox or GUITickBox,
            Get = c => c switch
            {
                GUITextBox tbx => tbx.Text ?? "",
                GUITextBlock tb => tb.Text?.SanitizedValue ?? "",
                GUIButton b => b.Text?.Value ?? "",
                GUITickBox t => t.Text?.Value ?? "",
                _ => ""
            },
            Set = (c, v) =>
            {
                string s = (string)v;
                switch (c)
                {
                    case GUITextBox tbx: tbx.Text = s; break;
                    case GUITextBlock tb: tb.Text = s; break;
                    case GUIButton b: b.Text = s; break;
                    case GUITickBox t: t.Text = s; break;
                }
            },
            CSharp = v => $"(({{T}})c).Text = {Added.Quote((string)v)};"   // {T} - тип элемента, подставляет Store.CodeFor
        });

        // ---------------- GUILayoutGroup
        All.Add(new Prop
        {
            Name = "AbsoluteSpacing", Group = "GUILayoutGroup", Kind = PropKind.Numeric, IsInt = true, Step = 1,
            AppliesTo = c => c is GUILayoutGroup,
            Get = c => ((GUILayoutGroup)c).AbsoluteSpacing, Set = (c, v) => ((GUILayoutGroup)c).AbsoluteSpacing = (int)v,
            CSharp = v => $"((GUILayoutGroup)c).AbsoluteSpacing = {v};"
        });
        All.Add(new Prop
        {
            Name = "RelativeSpacing", Group = "GUILayoutGroup", Kind = PropKind.Numeric, Step = 0.005f,
            AppliesTo = c => c is GUILayoutGroup,
            Get = c => ((GUILayoutGroup)c).RelativeSpacing, Set = (c, v) => ((GUILayoutGroup)c).RelativeSpacing = (float)v,
            CSharp = v => $"((GUILayoutGroup)c).RelativeSpacing = {F((float)v)};"
        });
        All.Add(new Prop
        {
            Name = "ChildAnchor", Group = "GUILayoutGroup", Kind = PropKind.Enum, EnumType = typeof(Anchor),
            AppliesTo = c => c is GUILayoutGroup,
            Get = c => ((GUILayoutGroup)c).ChildAnchor, Set = (c, v) => ((GUILayoutGroup)c).ChildAnchor = (Anchor)v,
            CSharp = v => $"((GUILayoutGroup)c).ChildAnchor = Anchor.{v};"
        });
        All.Add(new Prop
        {
            Name = "Stretch", Group = "GUILayoutGroup", Kind = PropKind.Bool,
            AppliesTo = c => c is GUILayoutGroup,
            Get = c => ((GUILayoutGroup)c).Stretch, Set = (c, v) => ((GUILayoutGroup)c).Stretch = (bool)v,
            CSharp = v => $"((GUILayoutGroup)c).Stretch = {((bool)v ? "true" : "false")};"
        });
        All.Add(new Prop
        {
            Name = "IsHorizontal", Group = "GUILayoutGroup", Kind = PropKind.Bool,
            AppliesTo = c => c is GUILayoutGroup,
            Get = c => ((GUILayoutGroup)c).IsHorizontal, Set = (c, v) => ((GUILayoutGroup)c).IsHorizontal = (bool)v,
            CSharp = v => $"((GUILayoutGroup)c).IsHorizontal = {((bool)v ? "true" : "false")};"
        });

        // ---------------- GUIListBox
        All.Add(new Prop
        {
            Name = "Spacing", Group = "GUIListBox", Kind = PropKind.Numeric, IsInt = true, Step = 1,
            AppliesTo = c => c is GUIListBox,
            Get = c => ((GUIListBox)c).Spacing, Set = (c, v) => ((GUIListBox)c).Spacing = (int)v,
            CSharp = v => $"((GUIListBox)c).Spacing = {v};"
        });
        All.Add(new Prop
        {
            Name = "ListPadding", Group = "GUIListBox", Kind = PropKind.Numeric, Count = 4, Step = 1,
            AppliesTo = c => c is GUIListBox,
            Get = c => ((GUIListBox)c).Padding, Set = (c, v) => ((GUIListBox)c).Padding = (Vector4)v,
            CSharp = v => { var q = (Vector4)v; return $"((GUIListBox)c).Padding = new Vector4({F(q.X)}, {F(q.Y)}, {F(q.Z)}, {F(q.W)});"; }
        });
    }

    private static void AddRt(string name, int count, bool isInt, float step,
        Func<GUIComponent, object> get, Action<GUIComponent, object> set, Func<object, string> code)
    {
        All.Add(new Prop
        {
            Name = name, Group = "RectTransform", Kind = PropKind.Numeric, Count = count, IsInt = isInt, Step = step,
            Get = get, Set = set, CSharp = v => $"c.RectTransform.{name} = {code(v)};"
        });
    }

    public static Prop? ByName(string name) => All.FirstOrDefault(p => p.Name == name);

    /// <summary>После правки размеров просим раскладки и списки пересчитать детей.</summary>
    public static void MarkLayoutDirty(GUIComponent c)
    {
        for (GUIComponent? p = c; p != null; p = p.Parent)
        {
            if (p is GUILayoutGroup lg) { lg.NeedsToRecalculate = true; }
            if (p is GUIListBox lb) { lb.RecalculateChildren(); }
        }
    }
}
