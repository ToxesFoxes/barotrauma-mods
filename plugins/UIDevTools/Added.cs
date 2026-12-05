using System;
using System.Collections.Generic;
using System.Linq;
using System.Text;
using System.Text.Json.Serialization;
using Barotrauma;
using Microsoft.Xna.Framework;

namespace UIDevTools;

/// <summary>Элемент, добавленный через редактор: как его создать и под кем.</summary>
public sealed class AddedElement
{
    public string Uid { get; set; } = "";
    public string Screen { get; set; } = "";
    /// <summary>Путь к родителю (для GUIListBox - к его Content).</summary>
    public string ParentPath { get; set; } = "";
    public string Type { get; set; } = "GUIFrame";
    public string? Style { get; set; }
    public string? Text { get; set; }
    public float[] Size { get; set; } = { 0.3f, 0.1f };

    [JsonIgnore] public WeakReference<GUIComponent>? Live;
    [JsonIgnore] public string Tag => Prefix + Uid;
    public const string Prefix = "uidt-";
}

/// <summary>Добавление элементов: создание, удаление, пересоздание при новом построении экрана.</summary>
public static class Added
{
    public static readonly List<AddedElement> Items = new();

    /// <summary>Типы, которые умеет создавать редактор, и разумные начальные значения.</summary>
    public static readonly (string Type, string Label, string? Style, string? Text, float W, float H)[] Kinds =
    {
        ("GUIFrame", "Frame", "InnerFrame", null, 0.4f, 0.3f),
        ("GUITextBlock", "Text", null, "New text", 0.3f, 0.08f),
        ("GUIButton", "Button", "GUIButtonSmall", "Button", 0.25f, 0.08f),
        ("GUILayoutGroup", "Layout", null, null, 0.5f, 0.2f),
        ("GUIListBox", "List", null, null, 0.4f, 0.4f),
        ("GUITextBox", "Text box", null, "", 0.3f, 0.08f),
        ("GUITickBox", "Tick box", null, "Tick box", 0.3f, 0.06f),
    };

    public static bool IsAdded(GUIComponent c) => c.UserData is string s && s.StartsWith(AddedElement.Prefix);

    public static AddedElement? Find(GUIComponent c) =>
        c.UserData is string s && s.StartsWith(AddedElement.Prefix) ? Items.FirstOrDefault(a => a.Tag == s) : null;

    /// <summary>У GUIListBox дети живут в Content.</summary>
    public static GUIComponent ContainerOf(GUIComponent parent) => parent is GUIListBox lb ? lb.Content : parent;

    public static GUIComponent Create(GUIComponent selected, string type)
    {
        var kind = Kinds.FirstOrDefault(k => k.Type == type);
        if (kind.Type == null) { throw new Exception("unknown type " + type); }
        var parent = ContainerOf(selected);
        var a = new AddedElement
        {
            Uid = Guid.NewGuid().ToString("N").Substring(0, 8),
            Screen = Store.ScreenName(),
            ParentPath = Store.PathOf(parent),
            Type = kind.Type,
            Style = kind.Style,
            Text = kind.Text,
            Size = new[] { kind.W, kind.H }
        };
        Items.Add(a);
        var c = Instantiate(a, parent);
        Props.MarkLayoutDirty(c);
        return c;
    }

    public static GUIComponent Instantiate(AddedElement a, GUIComponent parent)
    {
        var rt = new RectTransform(new Vector2(a.Size[0], a.Size[1]), parent.RectTransform, Anchor.Center);
        GUIComponent c = a.Type switch
        {
            "GUITextBlock" => new GUITextBlock(rt, a.Text ?? "", font: GUIStyle.SmallFont, textAlignment: Alignment.Center),
            "GUIButton" => new GUIButton(rt, a.Text ?? "", style: a.Style ?? "GUIButtonSmall"),
            "GUILayoutGroup" => new GUILayoutGroup(rt) { Stretch = true },
            "GUIListBox" => new GUIListBox(rt),
            "GUITextBox" => new GUITextBox(rt, a.Text ?? "", font: GUIStyle.SmallFont),
            "GUITickBox" => new GUITickBox(rt, a.Text ?? "", font: GUIStyle.SmallFont),
            _ => new GUIFrame(rt, style: a.Style ?? "InnerFrame"),
        };
        c.UserData = a.Tag;
        a.Live = new WeakReference<GUIComponent>(c);
        return c;
    }

    public static void Remove(GUIComponent c)
    {
        var a = Find(c) ?? throw new Exception(Lang.L("only elements added in the editor can be deleted", "можно удалять только элементы, добавленные в редакторе"));
        var parent = c.Parent;
        parent?.RemoveChild(c);
        if (parent != null) { Props.MarkLayoutDirty(parent); }
        Items.Remove(a);
        Store.ForgetPathsContaining("#" + a.Tag);
    }

    /// <summary>Пересоздаёт добавленные элементы, если игра заново построила экран и их там нет.</summary>
    public static void Recreate(IReadOnlyList<GUIComponent> roots)
    {
        string screen = Store.ScreenName();
        foreach (var a in Items)
        {
            if (a.Screen != screen) { continue; }
            if (a.Live != null && a.Live.TryGetTarget(out var live) && live.Parent != null && roots.Contains(Store.RootOf(live))) { continue; }
            var parent = Store.Resolve(a.ParentPath, roots);
            if (parent == null) { continue; }
            var existing = parent.Children.FirstOrDefault(ch => ch?.UserData as string == a.Tag);
            if (existing != null) { a.Live = new WeakReference<GUIComponent>(existing); continue; }
            var c = Instantiate(a, parent);
            Props.MarkLayoutDirty(c);
        }
    }

    /// <summary>C# для патча: создание элемента (правки его свойств добавляет Store.Snippet).</summary>
    public static string CreationCode(AddedElement a)
    {
        string size = $"new Vector2({F(a.Size[0])}, {F(a.Size[1])})";
        string rt = $"new RectTransform({size}, parent.RectTransform, Anchor.Center)";
        string text = Quote(a.Text ?? "");
        string ctor = a.Type switch
        {
            "GUITextBlock" => $"new GUITextBlock({rt}, {text}, font: GUIStyle.SmallFont, textAlignment: Alignment.Center)",
            "GUIButton" => $"new GUIButton({rt}, {text}, style: {Quote(a.Style ?? "GUIButtonSmall")})",
            "GUILayoutGroup" => $"new GUILayoutGroup({rt}) {{ Stretch = true }}",
            "GUIListBox" => $"new GUIListBox({rt})",
            "GUITextBox" => $"new GUITextBox({rt}, {text}, font: GUIStyle.SmallFont)",
            "GUITickBox" => $"new GUITickBox({rt}, {text}, font: GUIStyle.SmallFont)",
            _ => $"new GUIFrame({rt}, style: {Quote(a.Style ?? "InnerFrame")})",
        };
        var sb = new StringBuilder();
        sb.Append("// ").Append(a.Screen).Append(": add under ").Append(a.ParentPath).Append('\n');
        sb.Append("var c = ").Append(ctor).Append(";\n");
        return sb.ToString();
    }

    private static string F(float x) => Prop.FormatNum(x, false) + "f";
    public static string Quote(string s) => "\"" + s.Replace("\\", "\\\\").Replace("\"", "\\\"").Replace("\n", "\\n") + "\"";
}
