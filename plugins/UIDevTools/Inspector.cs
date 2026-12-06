using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Reflection;
using Barotrauma;
using HarmonyLib;
using Microsoft.Xna.Framework;
using Microsoft.Xna.Framework.Graphics;
using Microsoft.Xna.Framework.Input;

namespace UIDevTools;

/// <summary>
/// Инспектор интерфейса: F12 (или Ctrl+Shift+I) - открыть/закрыть, Ctrl+Shift+C - режим выбора.
/// В режиме выбора наведение подсвечивает элемент, колесо перебирает элементы под курсором
/// (от верхнего к нижнему), клик выбирает, ПКМ отменяет. Панель собрана из штатных элементов игры.
/// </summary>
public static class Inspector
{
    private const int BlockerOrder = 998, PanelOrder = 999;

    private static readonly FieldInfo? updateListField = AccessTools.Field(typeof(GUI), "updateList");

    public static bool Open;
    public static bool PickMode;
    private static GUIComponent? selected, hovered, pendingSelect;
    public static GUIComponent? Selected => selected;
    /// <summary>Элемент под курсором в браузерном редакторе (подсвечивается и в игре, если инспектор открыт).</summary>
    public static GUIComponent? ExternalHover;
    private static readonly List<GUIComponent> candidates = new();
    private static int pickDepth;
    private static Point lastMouse;
    private static bool panelLeft;
    private static int frame;
    private static bool selectionAttached = true;
    private static string status = "";

    // интерфейс панели
    private static GUIFrame? panel, blocker;
    private static GUITextBlock? infoText, statusText;
    private static GUIListBox? treeList, propsList;
    private static GUITickBox? autoTick;
    private static int builtW, builtH;
    private static int rowH;

    private sealed class Field
    {
        public Prop P = null!;
        public GUITextBlock Label = null!;
        public GUITextBox[]? Boxes;
        public GUITickBox? Tick;
        public GUIDropDown? Drop;
        public List<object>? DropValues;
    }
    private static readonly List<Field> fields = new();
    private static readonly Dictionary<GUITextBox, (Field F, int I)> boxIndex = new();
    private static bool suppress;

    // повтор стрелок при удержании
    private static Keys heldKey;
    private static float heldTime, repeatTime;

    // ================================================================== хуки

    /// <summary>Префикс GUI.Update: список обновления уже собран экраном, добавляем свой слой поверх.</summary>
    public static void BeforeGuiUpdate()
    {
        HandleHotkeys();
        if (!Open) { return; }
        EnsurePanel();
        if (PickMode) { blocker!.AddToGUIUpdateList(order: BlockerOrder); }
        panel!.AddToGUIUpdateList(order: PanelOrder);
    }

    /// <summary>Постфикс GUI.Update: список обновления заполнен, MouseOn посчитан.</summary>
    public static void AfterGuiUpdate(float deltaTime)
    {
        frame++;
        List<GUIComponent>? roots = null;

        if (Store.AutoApply && (Store.Edits.Count > 0 || Added.Items.Count > 0) && frame % 30 == 0)
        {
            roots = Roots();
            try { Store.ApplySaved(roots); }
            catch (Exception e) { Plugin.Log("[UIDevTools] auto-apply: " + e.Message, true); }
        }

        if (!Open || panel == null) { return; }

        if (pendingSelect != null)
        {
            var s = pendingSelect;
            pendingSelect = null;
            Select(s);
        }

        hovered = null;
        Vector2 mouse = PlayerInput.MousePosition;
        bool overPanel = panel.Rect.Contains(mouse) || (GUI.MouseOn != blocker && IsOurs(GUI.MouseOn));

        if (PickMode && !overPanel)
        {
            roots ??= Roots();
            UpdateCandidates(mouse.ToPoint());
            int wheel = PlayerInput.ScrollWheelSpeed;
            if (wheel != 0 && candidates.Count > 0)
            {
                pickDepth = Math.Clamp(pickDepth + (wheel < 0 ? 1 : -1), 0, candidates.Count - 1);
            }
            hovered = candidates.Count > 0 ? candidates[Math.Min(pickDepth, candidates.Count - 1)] : null;
            if (PlayerInput.PrimaryMouseButtonClicked() && hovered != null)
            {
                PickMode = false;
                Select(hovered);
            }
            else if (PlayerInput.SecondaryMouseButtonClicked())
            {
                PickMode = false;
                SetStatus(Lang.L("Pick cancelled", "Выбор отменён"));
            }
        }
        else if (GUI.MouseOn is GUIComponent m && treeList != null && treeList.Content.IsParentOf(m))
        {
            // наведение на строку дерева подсвечивает её элемент
            for (GUIComponent? c = m; c != null && c != treeList; c = c.Parent)
            {
                if (c.UserData is GUIComponent target) { hovered = target; break; }
            }
        }

        UpdateFieldInput(deltaTime);

        if (frame % 15 == 0 && selected != null)
        {
            roots ??= Roots();
            selectionAttached = roots.Contains(Store.RootOf(selected));
            RefreshFields(false);
            UpdateInfo();
        }
    }

    /// <summary>Рисуем подсветку перед курсором (поверх всего интерфейса).</summary>
    public static void DrawOverlay(SpriteBatch sb)
    {
        if (!Open) { return; }
        GUIComponent? h = hovered ?? ExternalHover;
        try
        {
            if (selected != null && selected != h)
            {
                if (selected.Parent != null) { GUI.DrawRectangle(sb, selected.Parent.Rect, new Color(80, 200, 120) * 0.5f, false, 0, 1); }
                GUI.DrawRectangle(sb, selected.Rect, new Color(255, 160, 40), false, 0, 2);
            }
            if (h != null)
            {
                Rectangle r = h.Rect;
                if (h.Parent != null) { GUI.DrawRectangle(sb, h.Parent.Rect, new Color(80, 200, 120) * 0.6f, false, 0, 1); }
                GUI.DrawRectangle(sb, r, new Color(60, 140, 255) * 0.25f, true);
                GUI.DrawRectangle(sb, r, new Color(90, 170, 255), false, 0, 2);

                string label = Label(h, true) + $"   {r.X},{r.Y}  {r.Width}x{r.Height}";
                if (PickMode && candidates.Count > 1) { label += $"   [{pickDepth + 1}/{candidates.Count}, wheel]"; }
                GUIFont font = GUIStyle.SmallFont;
                Vector2 size = font.MeasureString(label);
                Vector2 pos = new Vector2(r.X, r.Y - size.Y - 8);
                if (pos.Y < 0) { pos.Y = r.Bottom + 4; }
                if (pos.Y + size.Y > GameMain.GraphicsHeight) { pos.Y = Math.Max(0, r.Y + 4); }
                pos.X = Math.Clamp(pos.X, 4, Math.Max(4, GameMain.GraphicsWidth - size.X - 8));
                GUI.DrawString(sb, pos, label, Color.White, Color.Black * 0.85f, 4, font);
            }
        }
        catch { /* рисование не должно ронять кадр */ }
    }

    // ================================================================== клавиши

    private static void HandleHotkeys()
    {
        bool ctrlShift = PlayerInput.IsCtrlDown() && PlayerInput.IsShiftDown();
        if (PlayerInput.KeyHit(Keys.F12) || (ctrlShift && PlayerInput.KeyHit(Keys.I)))
        {
            Open = !Open;
            PickMode = Open;
            if (Open) { SetPickMode(true); }
            else { hovered = null; }
        }
        else if (Open && ctrlShift && PlayerInput.KeyHit(Keys.C))
        {
            SetPickMode(!PickMode);
        }
        else if (Open && ctrlShift && PlayerInput.KeyHit(Keys.L))
        {
            // пересчитать вёрстку до конца: выбранный элемент или весь экран
            if (selected != null) { ToxesFoxes.Baro.UiLayout.Force(selected); }
            else { foreach (var r in Roots()) { ToxesFoxes.Baro.UiLayout.Force(r); } }
            SetStatus(Lang.L("Layout recalculated (Ctrl+Shift+L)", "Вёрстка пересчитана (Ctrl+Shift+L)"));
        }
    }

    // ================================================================== выбор элемента под курсором

    /// <summary>Standalone-редактор подставляет сюда своё дерево (в игре - список обновления GUI).</summary>
    public static Func<List<GUIComponent>>? UpdateListOverride;

    public static List<GUIComponent> UpdateList() => UpdateListOverride?.Invoke() ??
        updateListField?.GetValue(null) as List<GUIComponent> ?? new List<GUIComponent>();

    public static List<GUIComponent> Roots()
    {
        var set = new HashSet<GUIComponent>();
        var list = new List<GUIComponent>();
        foreach (var c in UpdateList())
        {
            if (c == null || IsOurs(c)) { continue; }
            var r = Store.RootOf(c);
            if (set.Add(r)) { list.Add(r); }
        }
        return list;
    }

    public static bool IsOurs(GUIComponent? c)
    {
        if (c == null) { return false; }
        if (c == blocker) { return true; }
        return panel != null && (c == panel || panel.IsParentOf(c));
    }

    private static void UpdateCandidates(Point mouse)
    {
        if (mouse != lastMouse) { pickDepth = 0; lastMouse = mouse; }
        candidates.Clear();
        var seen = new HashSet<GUIComponent>();
        var list = UpdateList();
        for (int i = list.Count - 1; i >= 0; i--)
        {
            var c = list[i];
            if (c == null || IsOurs(c) || !Hit(c, mouse)) { continue; }
            if (seen.Add(c)) { candidates.Add(c); }
        }
        // дети, которых родитель рисует сам и в списке обновления их нет
        if (candidates.Count > 0)
        {
            var deeper = new List<GUIComponent>();
            GUIComponent cur = candidates[0];
            while (true)
            {
                GUIComponent? next = null;
                foreach (var child in cur.Children.Reverse())
                {
                    if (child != null && !seen.Contains(child) && Hit(child, mouse)) { next = child; break; }
                }
                if (next == null) { break; }
                deeper.Add(next);
                seen.Add(next);
                cur = next;
            }
            deeper.Reverse();
            candidates.InsertRange(0, deeper);
        }
    }

    private static bool Hit(GUIComponent c, Point mouse)
    {
        if (!c.Visible || !c.Rect.Contains(mouse)) { return false; }
        for (GUIComponent? p = c.Parent; p != null; p = p.Parent)
        {
            if (!p.Visible) { return false; }
            if (p is GUIListBox lb && !lb.Rect.Contains(mouse)) { return false; }
        }
        return true;
    }

    // ================================================================== панель

    private static void EnsurePanel()
    {
        int gw = GameMain.GraphicsWidth, gh = GameMain.GraphicsHeight;
        if (panel != null && builtW == gw && builtH == gh) { return; }
        builtW = gw; builtH = gh;
        BuildPanel();
        if (selected != null) { Select(selected); }
    }

    private static Point PanelPos(int w) => new Point(panelLeft ? 16 : builtW - w - 16, 16);

    private static void BuildPanel()
    {
        int w = Math.Clamp((int)(builtH * 0.42f), 420, 900);
        int h = builtH - 32;
        rowH = Math.Max(18, (int)(GUIStyle.SmallFont.LineHeight * 1.35f));

        blocker = new GUIFrame(new RectTransform(new Point(builtW, builtH), null), style: null, color: Color.Transparent)
        {
            CanBeFocused = true
        };

        panel = new GUIFrame(new RectTransform(new Point(w, h), null) { AbsoluteOffset = PanelPos(w) },
            style: null, color: new Color(16, 20, 24, 242));
        var content = new GUILayoutGroup(new RectTransform(new Vector2(0.96f, 0.98f), panel.RectTransform, Anchor.Center))
        {
            Stretch = true,
            AbsoluteSpacing = 4
        };

        // --- верхняя строка
        var header = new GUILayoutGroup(Row(content, 0.04f, rowH + 8), isHorizontal: true)
        {
            Stretch = true,
            AbsoluteSpacing = 3
        };
        new GUITextBlock(new RectTransform(new Vector2(0.12f, 1f), header.RectTransform), "UI DevTools",
            textColor: new Color(255, 160, 40), font: GUIStyle.SubHeadingFont);
        Button(header, 0.12f, Lang.L("Pick", "Выбор"), Lang.L("Pick mode (Ctrl+Shift+C)", "Режим выбора (Ctrl+Shift+C)"), () => SetPickMode(true));
        Button(header, 0.11f, Lang.L("Parent", "Родитель"), Lang.L("Select the parent", "Выбрать родителя"), () => { if (selected?.Parent != null) { pendingSelect = selected.Parent; } });
        Button(header, 0.11f, Lang.L("Revert", "Откат"), Lang.L("Restore the original values of the selected element", "Вернуть исходные значения выбранного элемента"), RevertSelected);
        Button(header, 0.11f, Lang.L("Export", "Экспорт"), Lang.L("Write edits to edits.json", "Записать правки в edits.json"), Export);
        Button(header, 0.08f, "PNG", Lang.L("Save the selected element as PNG with a transparent background (exports folder next to the DLL)", "Сохранить выбранный элемент в PNG с прозрачным фоном (папка exports рядом с DLL)"), ExportPng);
        Button(header, 0.1f, "Web", Lang.L("Open the browser editor", "Открыть браузерный редактор"), OpenWeb);
        Button(header, 0.06f, Lang.Ru ? "RU" : "EN", Lang.L("Language: English / Russian", "Язык: английский / русский"), () =>
        {
            Lang.Set(Lang.Ru ? "en" : "ru");
            builtW = 0;   // пересобрать панель на новом языке
        });
        Button(header, 0.08f, "<>", Lang.L("Move the panel to the other side", "Перенести панель на другую сторону"), () =>
        {
            panelLeft = !panelLeft;
            panel!.RectTransform.AbsoluteOffset = PanelPos(panel.Rect.Width);
        });
        Button(header, 0.07f, "X", Lang.L("Close (F12)", "Закрыть (F12)"), () => { Open = false; PickMode = false; });

        autoTick = new GUITickBox(Row(content, 0.025f, rowH),
            Lang.L("Apply saved edits on every screen (user styles)", "Применять сохранённые правки на каждом экране (свои стили)"), font: GUIStyle.SmallFont)
        {
            Selected = Store.AutoApply,
            ToolTip = Lang.L("Every half second, find the elements from edits.json by path and set their saved values", "Каждые полсекунды находить элементы из edits.json по пути и выставлять им сохранённые значения"),
            OnSelected = tb =>
            {
                if (suppress) { return true; }
                Store.AutoApply = tb.Selected;
                Store.Save();
                SetStatus(Store.AutoApply ? Lang.L("Auto-apply ON (saved to edits.json)", "Автоприменение ВКЛ (записано в edits.json)") : Lang.L("Auto-apply OFF", "Автоприменение ВЫКЛ"));
                return true;
            }
        };

        infoText = new GUITextBlock(Row(content, 0.09f, rowH * 4), "",
            font: GUIStyle.SmallFont, wrap: true) { TextColor = new Color(200, 210, 220) };

        new GUITextBlock(Row(content, 0.025f, rowH), Lang.L("Tree (parents / selected / children)", "Дерево (родители / выбранный / дети)"),
            font: GUIStyle.SmallFont) { TextColor = new Color(120, 180, 255) };
        treeList = new GUIListBox(new RectTransform(new Vector2(1f, 0.30f), content.RectTransform))
        {
            OnSelected = (_, obj) =>
            {
                if (obj is GUIComponent c && c != selected) { pendingSelect = c; }
                return true;
            }
        };

        new GUITextBlock(Row(content, 0.025f, rowH),
            Lang.L("Properties (Up/Down or wheel = step, Shift x10, Ctrl x0.1)", "Свойства (Вверх/Вниз или колесо = шаг, Shift x10, Ctrl x0.1)"), font: GUIStyle.SmallFont)
        { TextColor = new Color(120, 180, 255) };
        propsList = new GUIListBox(new RectTransform(new Vector2(1f, 0.44f), content.RectTransform))
        {
            AllowArrowKeyScroll = false
        };

        statusText = new GUITextBlock(Row(content, 0.025f, rowH), status,
            font: GUIStyle.SmallFont) { TextColor = new Color(160, 230, 160) };

        content.Recalculate();
        fields.Clear();
        boxIndex.Clear();
        UpdateInfo();
    }

    /// <summary>Строка вертикальной раскладки: на всю ширину, высота относительная, но не меньше minHeight.</summary>
    private static RectTransform Row(GUILayoutGroup parent, float relHeight, int minHeight) =>
        new RectTransform(new Vector2(1f, relHeight), parent.RectTransform) { MinSize = new Point(0, minHeight) };

    private static void Button(GUILayoutGroup parent, float width, string text, string tip, Action onClick)
    {
        new GUIButton(new RectTransform(new Vector2(width, 1f), parent.RectTransform), text, style: "GUIButtonSmall")
        {
            ToolTip = tip,
            OnClicked = (_, _) => { onClick(); return true; }
        };
    }

    /// <summary>Язык сменили в браузере - пересобрать панель на следующем кадре.</summary>
    public static void LanguageChanged() => builtW = 0;

    /// <summary>Выбор из браузерного редактора.</summary>
    public static void ExternalSelect(GUIComponent? c)
    {
        if (c == null) { return; }
        if (panel != null) { pendingSelect = c; } else { selected = c; }
    }

    private static void OpenWeb()
    {
        if (Server.Port == 0) { SetStatus(Lang.L("Web server is not running", "Веб-сервер не запущен")); return; }
        try
        {
            System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo(Server.Url) { UseShellExecute = true });
            SetStatus(Lang.L("Opened ", "Открыто: ") + Server.Url);
        }
        catch (Exception e) { SetStatus(Lang.L("Can't open browser: ", "Не удалось открыть браузер: ") + e.Message); }
    }

    private static void SetPickMode(bool on)
    {
        PickMode = on;
        SetStatus(on ? Lang.L("Pick mode: hover, wheel = depth, click = select, RMB = cancel", "Режим выбора: наведение, колесо = глубина, клик = выбрать, ПКМ = отмена") : Lang.L("Pick mode off", "Режим выбора выключен"));
    }

    private static void SetStatus(string s)
    {
        status = s;
        if (statusText != null) { statusText.Text = s; }
    }

    // ================================================================== выбор

    private static void Select(GUIComponent c)
    {
        selected = c;
        selectionAttached = true;
        if (panel == null) { return; }
        RebuildTree();
        RebuildProps();
        UpdateInfo();
        SetStatus(Lang.L("Selected ", "Выбран ") + Label(c, false));
    }

    public static string Label(GUIComponent c, bool withRect)
    {
        string s = c.GetType().Name;
        string? ud = Store.UserDataKey(c);
        if (ud != null) { s += " #" + ud; }
        else if (c.UserData != null) { s += " <" + c.UserData.GetType().Name + ">"; }
        if (c is GUITextBlock tb)
        {
            string t = tb.Text?.SanitizedValue ?? "";
            if (t.Length > 0) { s += " \"" + (t.Length > 30 ? t.Substring(0, 30) + "..." : t).Replace("\n", " ") + "\""; }
        }
        if (!withRect && c.CountChildren > 0) { s += $" ({c.CountChildren})"; }
        if (!c.Visible) { s += " [hidden]"; }
        return s;
    }

    private static void UpdateInfo()
    {
        if (infoText == null) { return; }
        if (selected == null)
        {
            infoText.Text = Lang.L("Nothing selected. Press Pick and click an element.", "Ничего не выбрано. Нажмите «Выбор» и кликните элемент.");
            return;
        }
        var r = selected.Rect;
        var rt = selected.RectTransform;
        string edited = Store.Find(selected) is ElementEdit e ? $"   {Lang.L("edited", "правок")}: {e.Props.Count}" : "";
        infoText.Text =
            $"{Label(selected, true)}{(selectionAttached ? "" : Lang.L("   (NOT ON SCREEN - re-pick)", "   (НЕТ НА ЭКРАНЕ - выберите заново)"))}{edited}\n" +
            $"Rect {r.X},{r.Y} {r.Width}x{r.Height}   {Lang.L("Scale", "Масштаб")} {rt.Scale.X:0.##}   {Lang.L("Screen", "Экран")} {Store.ScreenName()}\n" +
            $"{Lang.L("Path", "Путь")} {Store.PathOf(selected)}";
    }

    // ================================================================== дерево

    private static void RebuildTree()
    {
        if (treeList == null || selected == null) { return; }
        treeList.ClearChildren();
        var chain = new List<GUIComponent>();
        for (GUIComponent? p = selected.Parent; p != null; p = p.Parent) { chain.Add(p); }
        chain.Reverse();
        int depth = 0;
        foreach (var p in chain) { TreeRow(p, depth++, false); }
        TreeRow(selected, depth, true);
        int n = 0;
        foreach (var child in selected.Children)
        {
            if (child == null) { continue; }
            if (++n > 300) { TreeRowText("...", depth + 1); break; }
            TreeRow(child, depth + 1, false);
        }
        treeList.RecalculateChildren();
        treeList.UpdateScrollBarSize();
        // выбранная строка - в видимую часть
        float total = treeList.TotalSize, view = treeList.Content.Rect.Height;
        if (total > view) { treeList.BarScroll = Math.Clamp((float)(depth * rowH - view / 3) / (total - view), 0f, 1f); }
    }

    private static void TreeRow(GUIComponent c, int depth, bool isSelected)
    {
        string prefix = new string(' ', depth * 2) + (isSelected ? "> " : (depth > 0 ? "- " : ""));
        var tb = new GUITextBlock(new RectTransform(new Point(treeList!.Content.Rect.Width, rowH), treeList.Content.RectTransform),
            prefix + Label(c, false), font: GUIStyle.SmallFont)
        {
            UserData = c,
            CanBeFocused = true,
            TextColor = isSelected ? new Color(255, 170, 60) : (c.Visible ? new Color(210, 215, 220) : new Color(120, 120, 120)),
            HoverColor = new Color(60, 140, 255, 90),
            SelectedColor = new Color(60, 140, 255, 60)
        };
        if (Store.Find(c) != null) { tb.TextColor = new Color(255, 230, 90); }
    }

    private static void TreeRowText(string text, int depth)
    {
        new GUITextBlock(new RectTransform(new Point(treeList!.Content.Rect.Width, rowH), treeList.Content.RectTransform),
            new string(' ', depth * 2) + text, font: GUIStyle.SmallFont) { CanBeFocused = false };
    }

    // ================================================================== свойства

    private static void RebuildProps()
    {
        if (propsList == null || selected == null) { return; }
        propsList.ClearChildren();
        fields.Clear();
        boxIndex.Clear();
        int width = propsList.Content.Rect.Width;
        string group = "";
        foreach (var p in Props.All)
        {
            if (!p.AppliesTo(selected)) { continue; }
            if (p.Group != group)
            {
                group = p.Group;
                new GUITextBlock(new RectTransform(new Point(width, rowH), propsList.Content.RectTransform), group,
                    font: GUIStyle.SmallFont) { TextColor = new Color(120, 180, 255), CanBeFocused = false };
            }
            fields.Add(BuildField(p, width));
        }
        propsList.RecalculateChildren();
        propsList.UpdateScrollBarSize();
        RefreshFields(true);
    }

    private static Field BuildField(Prop p, int width)
    {
        var row = new GUILayoutGroup(new RectTransform(new Point(width, rowH + 4), propsList!.Content.RectTransform), isHorizontal: true)
        {
            Stretch = true,
            AbsoluteSpacing = 2,
            CanBeFocused = false
        };
        var f = new Field { P = p };
        f.Label = new GUITextBlock(new RectTransform(new Vector2(0.34f, 1f), row.RectTransform), p.Name, font: GUIStyle.SmallFont)
        {
            CanBeFocused = false
        };
        const float rest = 0.66f;
        switch (p.Kind)
        {
            case PropKind.Numeric:
                f.Boxes = new GUITextBox[p.Count];
                for (int i = 0; i < p.Count; i++)
                {
                    var box = new GUITextBox(new RectTransform(new Vector2(rest / p.Count, 1f), row.RectTransform), "",
                        font: GUIStyle.SmallFont, createPenIcon: false);
                    box.OnTextChanged += (_, _) => { OnNumericTyped(f); return true; };
                    f.Boxes[i] = box;
                    boxIndex[box] = (f, i);
                }
                break;
            case PropKind.Bool:
                f.Tick = new GUITickBox(new RectTransform(new Vector2(rest, 1f), row.RectTransform), "", font: GUIStyle.SmallFont)
                {
                    OnSelected = tb =>
                    {
                        if (!suppress && selected != null) { Store.Apply(selected, p, tb.Selected); AfterEdit(f); }
                        return true;
                    }
                };
                break;
            case PropKind.Enum:
            case PropKind.Font:
                var values = p.Kind == PropKind.Enum
                    ? Enum.GetValues(p.EnumType!).Cast<object>().ToList()
                    : Props.AllFonts().Cast<object>().ToList();
                f.DropValues = values;
                f.Drop = new GUIDropDown(new RectTransform(new Vector2(rest, 1f), row.RectTransform), elementCount: Math.Min(values.Count, 10));
                for (int i = 0; i < values.Count; i++)
                {
                    f.Drop.AddItem(p.Format(values[i]), i);
                }
                f.Drop.OnSelected = (_, obj) =>
                {
                    if (!suppress && selected != null && obj is int idx && idx < values.Count) { Store.Apply(selected, p, values[idx]); AfterEdit(f); }
                    return true;
                };
                break;
        }
        return f;
    }

    private static void OnNumericTyped(Field f)
    {
        if (suppress || selected == null || f.Boxes == null) { return; }
        var vals = new float[f.Boxes.Length];
        for (int i = 0; i < vals.Length; i++)
        {
            string t = f.Boxes[i].Text.Trim().Replace(',', '.');
            if (!float.TryParse(t, System.Globalization.NumberStyles.Float, System.Globalization.CultureInfo.InvariantCulture, out vals[i])) { return; }
        }
        object sample = f.P.Get(selected);
        Store.Apply(selected, f.P, f.P.FromFloats(vals, sample));
        AfterEdit(f);
    }

    private static void AfterEdit(Field f)
    {
        f.Label.TextColor = new Color(255, 230, 90);
        UpdateInfo();
    }

    private static void RefreshFields(bool force)
    {
        if (selected == null) { return; }
        var edit = Store.Find(selected);
        var focused = GUI.KeyboardDispatcher?.Subscriber;
        suppress = true;
        try
        {
            foreach (var f in fields)
            {
                if (!f.P.AppliesTo(selected)) { continue; }
                object v = f.P.Get(selected);
                f.Label.TextColor = edit != null && edit.Props.ContainsKey(f.P.Name) ? new Color(255, 230, 90) : new Color(200, 205, 210);
                if (f.Boxes != null)
                {
                    float[] vals = f.P.ToFloats(v);
                    for (int i = 0; i < f.Boxes.Length; i++)
                    {
                        if (!force && focused == f.Boxes[i]) { continue; }
                        string s = Prop.FormatNum(vals[i], f.P.IsInt);
                        if (vals[i] >= int.MaxValue) { s = "max"; }
                        if (f.Boxes[i].Text != s) { f.Boxes[i].Text = s; }
                    }
                }
                else if (f.Tick != null)
                {
                    bool b = (bool)v;
                    if (f.Tick.Selected != b) { f.Tick.SetSelected(b, callOnSelected: false); }
                }
                else if (f.Drop != null && f.DropValues != null && !f.Drop.Dropped)
                {
                    int idx = f.DropValues.FindIndex(x => Equals(x, v));
                    if (idx >= 0 && f.Drop.SelectedIndex != idx) { f.Drop.Select(idx); }
                    else if (idx < 0) { f.Drop.Text = f.P.Format(v); }
                }
            }
        }
        catch (Exception e) { Plugin.Log("[UIDevTools] refresh: " + e.Message, true); }
        finally { suppress = false; }
    }

    /// <summary>Шаг значения стрелками (в фокусе поля) и колесом (над полем).</summary>
    private static void UpdateFieldInput(float dt)
    {
        if (selected == null || propsList == null) { return; }

        // колесо над числовым полем
        GUITextBox? overBox = null;
        var mo = GUI.MouseOn;
        if (mo != null)
        {
            for (GUIComponent? c = mo; c != null && c != propsList; c = c.Parent)
            {
                if (c is GUITextBox tb && boxIndex.ContainsKey(tb)) { overBox = tb; break; }
            }
        }
        propsList.AllowMouseWheelScroll = overBox == null;
        int wheel = PlayerInput.ScrollWheelSpeed;
        if (overBox != null && wheel != 0)
        {
            var (f, i) = boxIndex[overBox];
            StepField(f, i, wheel > 0 ? 1 : -1);
        }

        // стрелки в фокусе
        if (GUI.KeyboardDispatcher?.Subscriber is GUITextBox focused && boxIndex.TryGetValue(focused, out var fi))
        {
            Keys k = PlayerInput.KeyDown(Keys.Up) ? Keys.Up : PlayerInput.KeyDown(Keys.Down) ? Keys.Down : Keys.None;
            if (k == Keys.None) { heldKey = Keys.None; return; }
            int dir = k == Keys.Up ? 1 : -1;
            if (k != heldKey)
            {
                heldKey = k; heldTime = 0; repeatTime = 0;
                StepField(fi.F, fi.I, dir);
                return;
            }
            heldTime += dt;
            if (heldTime > 0.4f)
            {
                repeatTime += dt;
                while (repeatTime > 0.05f) { repeatTime -= 0.05f; StepField(fi.F, fi.I, dir); }
            }
        }
        else { heldKey = Keys.None; }
    }

    private static void StepField(Field f, int i, int dir)
    {
        if (selected == null || f.Boxes == null) { return; }
        float mult = PlayerInput.IsShiftDown() ? 10f : PlayerInput.IsCtrlDown() ? 0.1f : 1f;
        float step = f.P.Step * mult;
        if (f.P.IsInt) { step = Math.Max(1f, (float)Math.Round(step)); }
        object cur = f.P.Get(selected);
        float[] vals = f.P.ToFloats(cur);
        if (vals[i] >= int.MaxValue) { return; }
        vals[i] = (float)Math.Round(vals[i] + dir * step, 4);
        Store.Apply(selected, f.P, f.P.FromFloats(vals, cur));
        suppress = true;
        try { f.Boxes[i].Text = Prop.FormatNum(f.P.ToFloats(f.P.Get(selected))[i], f.P.IsInt); }
        finally { suppress = false; }
        AfterEdit(f);
    }

    // ================================================================== действия

    private static void RevertSelected()
    {
        if (selected == null) { return; }
        int n = Store.Revert(selected);
        RefreshFields(true);
        RebuildTree();
        UpdateInfo();
        SetStatus(n > 0 ? Lang.L($"Reverted {n} propert{(n == 1 ? "y" : "ies")}", $"Возвращено свойств: {n}") : Lang.L("Nothing to revert", "Нечего возвращать"));
    }

    /// <summary>PNG выбранного элемента с прозрачным фоном -> exports\Тип_UserData_время.png рядом с DLL.</summary>
    private static void ExportPng()
    {
        if (selected == null) { SetStatus(Lang.L("Select an element first", "Сначала выберите элемент")); return; }
        string dir = Path.Combine(Path.GetDirectoryName(Store.FilePath ?? "") ?? "", "exports");
        string name = selected.GetType().Name + (Store.UserDataKey(selected) is string ud ? "_" + ud : "") + "_" + DateTime.Now.ToString("yyyyMMdd_HHmmss") + ".png";
        foreach (char ch in Path.GetInvalidFileNameChars()) { name = name.Replace(ch, '_'); }
        string file = Path.Combine(dir, name);
        SetStatus(Lang.L("Rendering PNG...", "Рисую PNG..."));
        Frames.ElementPngAsync(selected, 8, (png, err) =>
        {
            string msg;
            try
            {
                if (png == null) { throw err ?? new Exception("no image"); }
                Directory.CreateDirectory(dir);
                File.WriteAllBytes(file, png);
                msg = Lang.L("PNG saved: ", "PNG сохранён: ") + file;
                Plugin.Log("[UIDevTools] " + msg, false);
            }
            catch (Exception e) { msg = Lang.L("PNG failed: ", "PNG не удался: ") + e.Message; }
            Server.Post(() => SetStatus(msg));   // текст панели меняем только в главном потоке
        });
    }

    private static void Export()
    {
        if (Store.Save())
        {
            int props = Store.Edits.Sum(e => e.Props.Count);
            SetStatus(Lang.L($"Exported {Store.Edits.Count} element(s), {props} value(s) -> edits.json", $"Экспорт: элементов {Store.Edits.Count}, значений {props} -> edits.json"));
            Plugin.Log($"[UIDevTools] exported {Store.Edits.Count} element(s) to {Store.FilePath}", false);
        }
        else { SetStatus(Lang.L("Export failed, see console", "Экспорт не удался, см. консоль")); }
    }
}
