using System;
using System.Reflection;
using Barotrauma;

namespace ToxesFoxes.Baro;

/// <summary>
/// Пересчитать вёрстку дерева интерфейса до конца, сразу, не дожидаясь следующих кадров.
///
/// Зачем: игра пересчитывает раскладки лениво (GUILayoutGroup.NeedsToRecalculate, списки -
/// при следующем Update). Если мод меняет размеры, а игра в том же кадре ещё раз считает
/// старые значения, получается «растягивается, а потом ужимается обратно».
///
/// Приём из BaroUiPreview (lurmou, MIT, github.com/lurmou/BaroUiPreview), BaroUiHost.ForceLayout:
/// RectTransform.RecalculateAll(resize, scale, withChildren) через отражение и рекурсивный обход:
/// GUILayoutGroup.Recalculate(), GUIListBox.RecalculateChildren() + UpdateScrollBarSize().
/// Два прохода: размеры детей зависят от раскладки родителя и наоборот.
///
/// Файл общий для плагинов репозитория: подключается в .csproj как
/// &lt;Compile Include="..\..\shared\UiLayout.cs" Link="Shared\UiLayout.cs" /&gt; и попадает в каждую DLL
/// как internal-класс, поэтому плагины друг другу не мешают.
/// </summary>
internal static class UiLayout
{
    private static readonly MethodInfo? recalculateAll = typeof(RectTransform).GetMethod(
        "RecalculateAll", BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic);

    /// <summary>Пересчитать root и всё под ним. passes - сколько раз повторить (обычно 2).</summary>
    public static void Force(GUIComponent? root, int passes = 2)
    {
        if (root == null) { return; }
        for (int i = 0; i < Math.Max(1, passes); i++)
        {
            try { recalculateAll?.Invoke(root.RectTransform, new object[] { true, true, true }); }
            catch (TargetInvocationException) { /* пересчёт не критичен: обход ниже всё равно выполнится */ }
            Walk(root);
        }
    }

    /// <summary>Пересчитать root, а также всех его родителей (если изменился ребёнок внутри раскладки).</summary>
    public static void ForceWithParents(GUIComponent? c, int passes = 2)
    {
        if (c == null) { return; }
        var top = c;
        while (top.Parent != null) { top = top.Parent; }
        Force(top, passes);
    }

    private static void Walk(GUIComponent c)
    {
        switch (c)
        {
            case GUILayoutGroup lg:
                lg.Recalculate();
                break;
            case GUIListBox lb:
                lb.RecalculateChildren();
                lb.UpdateScrollBarSize();
                break;
        }
        foreach (var child in c.Children)
        {
            if (child != null) { Walk(child); }
        }
    }
}
