using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Runtime.CompilerServices;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;
using Barotrauma;

namespace UIDevTools;

public sealed class PropEdit
{
    public string From { get; set; } = "";
    public string To { get; set; } = "";
}

public sealed class ElementEdit
{
    public string Screen { get; set; } = "";
    public string Path { get; set; } = "";
    public string Type { get; set; } = "";
    public string? UserData { get; set; }
    public string? Text { get; set; }
    public Dictionary<string, PropEdit> Props { get; set; } = new();
    /// <summary>Готовые строки для патча (c - найденный элемент). Пишутся при экспорте.</summary>
    public List<string> CSharp { get; set; } = new();

    [JsonIgnore] public WeakReference<GUIComponent>? Live;
}

public sealed class EditsFile
{
    public string Game { get; set; } = "";
    public string Exported { get; set; } = "";
    public bool AutoApply { get; set; }
    public List<ElementEdit> Edits { get; set; } = new();
    public List<AddedElement> Added { get; set; } = new();
}

/// <summary>Правки за сессию и из edits.json, экспорт, поиск элемента по пути, автоприменение.</summary>
public static class Store
{
    public static readonly List<ElementEdit> Edits = new();
    private static readonly ConditionalWeakTable<GUIComponent, ElementEdit> byComponent = new();
    public static bool AutoApply;
    public static string? FilePath;

    private static readonly JsonSerializerOptions json = new()
    {
        WriteIndented = true,
        Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull
    };

    // ------------------------------------------------------------------ путь к элементу

    /// <summary>Standalone-редактор задаёт своё имя «экрана».</summary>
    public static string? ScreenOverride;
    public static string ScreenName() => ScreenOverride ?? Screen.Selected?.GetType().Name ?? "";

    /// <summary>UserData, если это что-то короткое и стабильное (строка, идентификатор, перечисление, число).</summary>
    public static string? UserDataKey(GUIComponent c)
    {
        string? s = c.UserData switch
        {
            null => null,
            string str => str,
            Identifier id => id.Value,
            Enum e => e.ToString(),
            int or long or short or byte or uint or float or double => Convert.ToString(c.UserData, System.Globalization.CultureInfo.InvariantCulture),
            _ => null
        };
        if (string.IsNullOrEmpty(s)) { return null; }
        s = s.Replace('/', '_').Replace('#', '_').Replace('[', '(').Replace(']', ')');
        return s.Length > 48 ? s.Substring(0, 48) : s;
    }

    public static string Segment(GUIComponent c, bool withIndex)
    {
        string seg = c.GetType().Name;
        if (withIndex && c.Parent != null)
        {
            seg += $"[{c.Parent.RectTransform.GetChildIndex(c.RectTransform)}]";
        }
        string? ud = UserDataKey(c);
        if (ud != null) { seg += "#" + ud; }
        return seg;
    }

    public static string PathOf(GUIComponent c)
    {
        var parts = new List<string>();
        for (GUIComponent? p = c; p != null; p = p.Parent)
        {
            parts.Add(Segment(p, true));
        }
        parts.Reverse();
        return string.Join("/", parts);
    }

    private static readonly Regex segRx = new(@"^([^\[#]+)(?:\[(\d+)\])?(?:#(.*))?$");

    /// <summary>Ищет элемент по пути среди деревьев, которые сейчас в списке обновления GUI.</summary>
    public static GUIComponent? Resolve(string path, IEnumerable<GUIComponent> roots)
    {
        var segs = path.Split('/');
        var parsed = segs.Select(s => segRx.Match(s)).ToArray();
        if (parsed.Any(m => !m.Success)) { return null; }

        foreach (var root in roots)
        {
            if (!Matches(root, parsed[0])) { continue; }
            GUIComponent? cur = root;
            for (int i = 1; i < parsed.Length && cur != null; i++)
            {
                var m = parsed[i];
                var kids = cur.Children.Where(k => k != null).ToList();
                GUIComponent? next = null;
                if (m.Groups[2].Success && int.TryParse(m.Groups[2].Value, out int idx) && idx < kids.Count && Matches(kids[idx], m))
                {
                    next = kids[idx];
                }
                else if (m.Groups[3].Success)
                {
                    next = kids.FirstOrDefault(k => Matches(k, m));
                }
                cur = next;
            }
            if (cur != null) { return cur; }
        }
        return null;
    }

    private static bool Matches(GUIComponent c, Match m)
    {
        if (c.GetType().Name != m.Groups[1].Value) { return false; }
        if (m.Groups[3].Success && UserDataKey(c) != m.Groups[3].Value) { return false; }
        return true;
    }

    // ------------------------------------------------------------------ учёт правок

    /// <summary>Быстрая проверка без вычисления пути: есть ли у элемента привязанная правка.</summary>
    public static bool IsBound(GUIComponent c) => byComponent.TryGetValue(c, out _);

    public static ElementEdit? Find(GUIComponent c)
    {
        if (byComponent.TryGetValue(c, out var e)) { return e; }
        string path = PathOf(c), screen = ScreenName();
        e = Edits.FirstOrDefault(x => x.Path == path && x.Screen == screen && (x.Live == null || !x.Live.TryGetTarget(out _)));
        if (e != null) { Bind(e, c); }
        return e;
    }

    private static void Bind(ElementEdit e, GUIComponent c)
    {
        e.Live = new WeakReference<GUIComponent>(c);
        byComponent.AddOrUpdate(c, e);
    }

    public static ElementEdit GetOrCreate(GUIComponent c)
    {
        var e = Find(c);
        if (e != null) { return e; }
        e = new ElementEdit
        {
            Screen = ScreenName(),
            Path = PathOf(c),
            Type = c.GetType().Name,
            UserData = UserDataKey(c),
            Text = (c as GUITextBlock)?.Text?.SanitizedValue is string t && t.Length > 0 ? (t.Length > 60 ? t.Substring(0, 60) : t) : null
        };
        Edits.Add(e);
        Bind(e, c);
        return e;
    }

    /// <summary>Меняет свойство и запоминает правку (исходное значение - при первой правке).</summary>
    public static void Apply(GUIComponent c, Prop p, object value)
    {
        var e = GetOrCreate(c);
        object cur = p.Get(c);
        if (!e.Props.TryGetValue(p.Name, out var pe))
        {
            pe = new PropEdit { From = p.Format(cur) };
            e.Props[p.Name] = pe;
        }
        p.Set(c, value);
        Props.MarkLayoutDirty(c);
        pe.To = p.Format(p.Get(c));
        if (pe.To == pe.From) { e.Props.Remove(p.Name); }
        if (e.Props.Count == 0) { Remove(e, c); }
    }

    /// <summary>Возвращает исходные значения элемента и забывает его правки.</summary>
    public static int Revert(GUIComponent c)
    {
        var e = Find(c);
        if (e == null) { return 0; }
        int n = 0;
        foreach (var kv in e.Props)
        {
            var p = Props.ByName(kv.Key);
            if (p == null) { continue; }
            if (p.TryParse(kv.Value.From, p.Get(c), out object v)) { p.Set(c, v); n++; }
        }
        Props.MarkLayoutDirty(c);
        Remove(e, c);
        return n;
    }

    private static void Remove(ElementEdit e, GUIComponent c)
    {
        Edits.Remove(e);
        byComponent.Remove(c);
    }

    // ------------------------------------------------------------------ файл

    public static void Load()
    {
        if (FilePath == null || !File.Exists(FilePath)) { return; }
        try
        {
            var f = JsonSerializer.Deserialize<EditsFile>(File.ReadAllText(FilePath), json);
            if (f == null) { return; }
            AutoApply = f.AutoApply;
            Edits.Clear();
            Edits.AddRange(f.Edits.Where(e => e.Props.Count > 0));
            UIDevTools.Added.Items.Clear();
            UIDevTools.Added.Items.AddRange(f.Added ?? new());
        }
        catch (Exception ex)
        {
            Plugin.Log("[UIDevTools] edits.json: " + ex.Message, true);
        }
    }

    /// <summary>Строки C# для патча: присваивания новых значений (c - найденный элемент).</summary>
    public static List<string> CodeFor(ElementEdit e) => e.Props
        .Select(kv => (p: Props.ByName(kv.Key), to: kv.Value.To))
        .Where(x => x.p != null)
        .Select(x => x.p!.TryParse(x.to, Sample(x.p), out object v) ? x.p.CSharp(v).Replace("{T}", e.Type) : $"// {x.p!.Name} = {x.to}")
        .ToList();

    /// <summary>Готовый кусок для вставки в патч: путь к элементу комментарием и присваивания.</summary>
    public static string Snippet(ElementEdit e)
    {
        var sb = new System.Text.StringBuilder();
        if (e.UserData != null && UIDevTools.Added.Items.FirstOrDefault(a => a.Tag == e.UserData) is AddedElement added)
        {
            sb.Append(UIDevTools.Added.CreationCode(added));   // элемент создан в редакторе: сначала его создание
        }
        else { sb.Append("// ").Append(e.Screen).Append(": ").Append(e.Path).Append('\n'); }
        if (e.Text != null) { sb.Append("// text: \"").Append(e.Text).Append("\"\n"); }
        foreach (var kv in e.Props) { sb.Append("// ").Append(kv.Key).Append(": ").Append(kv.Value.From).Append(" -> ").Append(kv.Value.To).Append('\n'); }
        foreach (var line in CodeFor(e)) { sb.Append(line).Append('\n'); }
        return sb.ToString();
    }

    /// <summary>Убирает правки элементов, путь которых содержит фрагмент (удалённые добавленные элементы).</summary>
    public static void ForgetPathsContaining(string fragment) => Edits.RemoveAll(e => e.Path.Contains(fragment));

    /// <summary>Записи для списка правок: правки элементов и добавленные элементы без правок.</summary>
    public static IEnumerable<(string Screen, string Path, string Type, string? UserData, string? Text, Dictionary<string, PropEdit> Props, string Code, GUIComponent? Live, bool IsAdded)> Overview()
    {
        foreach (var e in Edits)
        {
            GUIComponent? live = e.Live != null && e.Live.TryGetTarget(out var l) ? l : null;
            bool isAdded = e.UserData != null && e.UserData.StartsWith(AddedElement.Prefix);
            yield return (e.Screen, e.Path, e.Type, e.UserData, e.Text, e.Props, Snippet(e), live, isAdded);
        }
        foreach (var a in UIDevTools.Added.Items)
        {
            if (Edits.Any(e => e.UserData == a.Tag)) { continue; }
            GUIComponent? live = a.Live != null && a.Live.TryGetTarget(out var l) ? l : null;
            yield return (a.Screen, a.ParentPath + "/" + a.Type + "#" + a.Tag, a.Type, a.Tag, a.Text, new Dictionary<string, PropEdit>(),
                UIDevTools.Added.CreationCode(a), live, true);
        }
    }

    public static bool Save()
    {
        if (FilePath == null) { return false; }
        foreach (var e in Edits) { e.CSharp = CodeFor(e); }
        var f = new EditsFile
        {
            Game = GameMain.Version?.ToString() ?? "",
            Exported = DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss"),
            AutoApply = AutoApply,
            Edits = Edits,
            Added = UIDevTools.Added.Items
        };
        try
        {
            File.WriteAllText(FilePath, JsonSerializer.Serialize(f, json));
            return true;
        }
        catch (Exception ex)
        {
            Plugin.Log("[UIDevTools] can't save edits.json: " + ex.Message, true);
            return false;
        }
    }

    /// <summary>Значение нужного типа для разбора строки, когда живого элемента нет.</summary>
    private static object Sample(Prop p) => p.Kind switch
    {
        PropKind.Bool => false,
        PropKind.Enum => Enum.GetValues(p.EnumType!).GetValue(0)!,
        PropKind.Font => GUIStyle.Font,
        PropKind.Text => "",
        _ => p.Count switch
        {
            1 => p.IsInt ? 0 : 0f,
            2 => p.IsInt ? new Microsoft.Xna.Framework.Point() : new Microsoft.Xna.Framework.Vector2(),
            _ => p.IsInt ? new Microsoft.Xna.Framework.Color() : new Microsoft.Xna.Framework.Vector4()
        }
    };

    // ------------------------------------------------------------------ автоприменение (пользовательские стили)

    /// <summary>Находит элементы сохранённых правок и выставляет им значения, если те отличаются.</summary>
    public static void ApplySaved(IReadOnlyList<GUIComponent> roots)
    {
        UIDevTools.Added.Recreate(roots);
        string screen = ScreenName();
        foreach (var e in Edits)
        {
            if (e.Screen != screen) { continue; }
            GUIComponent? c = null;
            if (e.Live != null && e.Live.TryGetTarget(out var live) && roots.Contains(RootOf(live))) { c = live; }
            c ??= Resolve(e.Path, roots);
            if (c == null) { continue; }
            if (e.Live == null || !e.Live.TryGetTarget(out var l2) || l2 != c) { Bind(e, c); }

            bool changed = false;
            foreach (var kv in e.Props)
            {
                var p = Props.ByName(kv.Key);
                if (p == null || !p.AppliesTo(c)) { continue; }
                object cur = p.Get(c);
                if (p.Format(cur) == kv.Value.To) { continue; }
                if (p.TryParse(kv.Value.To, cur, out object v)) { p.Set(c, v); changed = true; }
            }
            if (changed) { Props.MarkLayoutDirty(c); }
        }
    }

    public static GUIComponent RootOf(GUIComponent c)
    {
        while (c.Parent != null) { c = c.Parent; }
        return c;
    }
}
