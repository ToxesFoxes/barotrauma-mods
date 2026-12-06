using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Threading;
using Barotrauma;
using Barotrauma.Networking;
using Microsoft.Xna.Framework;
using Microsoft.Xna.Framework.Graphics;

namespace UIDevTools.Standalone;

/// <summary>
/// Скрытое окно MonoGame с поднятым интерфейсом Barotrauma и пустым холстом.
/// Подъём интерфейса без игры - по мотивам BaroUiPreview (lurmou, MIT, github.com/lurmou/BaroUiPreview),
/// BaroUiHost.BootstrapBarotraumaUi: «пустой» GameMain с полями нашего Game, GameSettings, TextureLoader,
/// GUI.Init, тексты и стили из Vanilla.xml. Отличие: здесь постоянный цикл кадров с сервером редактора,
/// а не один снимок.
/// </summary>
public sealed class StandaloneGame : Game
{
    private readonly string baroDir;
    private readonly Options opt;
    private readonly GraphicsDeviceManager graphics;
    private SpriteBatch? sb;
    private GUIFrame? canvas;
    private int width, height;
    private static readonly Color Background = new(18, 21, 24);

    public StandaloneGame(string baroDir, Options opt)
    {
        this.baroDir = baroDir;
        this.opt = opt;
        width = opt.Width; height = opt.Height;
        graphics = new GraphicsDeviceManager(this)
        {
            PreferredBackBufferWidth = width,
            PreferredBackBufferHeight = height,
            IsFullScreen = false,
            SynchronizeWithVerticalRetrace = false,
            GraphicsProfile = GraphicsProfile.HiDef
        };
        IsFixedTimeStep = true;
        TargetElapsedTime = TimeSpan.FromSeconds(1.0 / 60);
        InactiveSleepTime = TimeSpan.Zero;   // окно скрыто и без фокуса - всё равно рисуем 60 кадров
        try
        {
            Window.Position = new Point(-32000, -32000);
            Window.IsBorderless = true;
            Window.Title = "UIDevTools Standalone";
        }
        catch { /* не на всех платформах */ }
    }

    // ------------------------------------------------------------------ запуск

    protected override void LoadContent()
    {
        sb = new SpriteBatch(GraphicsDevice);
        Bootstrap();

        string exeDir = AppContext.BaseDirectory;
        Lang.Load(exeDir);
        Store.ScreenOverride = "Standalone";
        Store.FilePath = Path.GetFullPath(opt.EditsFile ?? Path.Combine(exeDir, "standalone-edits.json"));
        Store.Load();

        canvas = CreateCanvas();
        Inspector.UpdateListOverride = () => Flatten(canvas);
        Server.Mode = "standalone";
        Server.ResizeCanvas = Resize;
        Server.Start(exeDir);

        // добавленные раньше элементы и их правки - обратно на холст
        try { Store.ApplySaved(new List<GUIComponent> { canvas }); }
        catch (Exception e) { Plugin.Log("[UIDevTools] restore: " + e.Message, true); }
        ToxesFoxes.Baro.UiLayout.Force(canvas);

        Plugin.Log($"[UIDevTools] standalone editor: {Server.Url}  canvas {width}x{height}, edits {Store.FilePath}", false);
        if (opt.Open && Server.Port > 0)
        {
            try { Process.Start(new ProcessStartInfo(Server.Url) { UseShellExecute = true }); } catch { }
        }
    }

    private void Bootstrap()
    {
        // 1. «пустой» GameMain на наших GraphicsDevice и сервисах
        var gameMain = (GameMain)RuntimeHelpers.GetUninitializedObject(typeof(GameMain));
        const BindingFlags inst = BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic;
        foreach (string name in new[] { "_graphicsDeviceService", "_graphicsDeviceManager", "Platform", "_services", "_content" })
        {
            var f = typeof(Game).GetField(name, inst);
            f?.SetValue(gameMain, f.GetValue(this));
        }
        SetStatic(typeof(GameMain), "Instance", gameMain);
        SetStatic(typeof(GameMain), "MainThread", Thread.CurrentThread);
        SetStatic(typeof(GameMain), "GraphicsWidth", width);
        SetStatic(typeof(GameMain), "GraphicsHeight", height);
        SetStatic(typeof(GameMain), "ScissorTestEnable", new RasterizerState { ScissorTestEnable = true });
        typeof(GameMain).GetField("spriteBatch", BindingFlags.Static | BindingFlags.Public | BindingFlags.NonPublic)?.SetValue(null, sb);
        // клиентские элементы ведут себя как в клиенте
        var client = (GameClient)RuntimeHelpers.GetUninitializedObject(typeof(GameClient));
        typeof(GameMain).GetField("Client", BindingFlags.Static | BindingFlags.Public | BindingFlags.NonPublic)?.SetValue(null, client);

        // 2. настройки: только в памяти, config_player.xml игры не сохраняем
        GameSettings.Init();
        var cfg = GameSettings.CurrentConfig;
        cfg.Language = new LanguageIdentifier(new Identifier(opt.Language));
        cfg.Graphics.Width = width;
        cfg.Graphics.Height = height;
        cfg.Graphics.HUDScale = opt.HudScale;
        cfg.Graphics.InventoryScale = opt.HudScale;
        cfg.Graphics.TextScale = 1f;
        SetConfigQuiet(cfg);

        // 3. текстуры, клавиатура, примитивы GUI
        TextureLoader.Init(GraphicsDevice, needsBmp: false);
        GUI.KeyboardDispatcher = new EventInput.KeyboardDispatcher(Window);
        GUI.Init();
        CrossThread.ProcessTasks();

        // 4. тексты и стили интерфейса из основного пакета игры
        string vanillaXml = Path.Combine(baroDir, "Content", "ContentPackages", "Vanilla.xml");
        if (!ContentPackage.TryLoad(vanillaXml).TryUnwrapSuccess(out var pkg) || pkg is not CorePackage core)
        {
            throw new InvalidOperationException("Can't load " + vanillaXml);
        }
        SetStatic(typeof(ContentPackageManager), "VanillaCorePackage", core);
        core.LoadFilesOfType<TextFile>();
        CrossThread.ProcessTasks();
        core.LoadFilesOfType<UIStyleFile>();
        CrossThread.ProcessTasks();

        TextManager.LanguageChanged();
        GUIStyle.RecalculateFonts();
        GUIStyle.RecalculateSizeRestrictions();
        CrossThread.ProcessTasks();
    }

    private static readonly FieldInfo? currentConfigField =
        typeof(GameSettings).GetField("currentConfig", BindingFlags.Static | BindingFlags.NonPublic);

    /// <summary>
    /// Настройки - только в память, мимо GameSettings.SetCurrentConfig: тот при смене разрешения/языка
    /// вызывает GameMain.ApplyGraphicsSettings и прочие части игры, которых здесь нет (и мог бы сохранить конфиг).
    /// </summary>
    private static void SetConfigQuiet(GameSettings.Config cfg)
    {
        if (currentConfigField != null) { currentConfigField.SetValue(null, cfg); }
        else { GameSettings.SetCurrentConfig(in cfg); }
    }

    private static void SetStatic(Type type, string name, object? value)
    {
        var p = type.GetProperty(name, BindingFlags.Static | BindingFlags.Public | BindingFlags.NonPublic);
        if (p?.SetMethod != null) { p.SetValue(null, value); return; }
        var f = type.GetField($"<{name}>k__BackingField", BindingFlags.Static | BindingFlags.NonPublic)
                ?? type.GetField(name, BindingFlags.Static | BindingFlags.Public | BindingFlags.NonPublic);
        f?.SetValue(null, value);
    }

    // ------------------------------------------------------------------ холст

    private GUIFrame CreateCanvas() =>
        new(new RectTransform(new Point(width, height), null), style: null, color: Background) { UserData = "canvas" };

    /// <summary>Дерево холста в порядке отрисовки - вместо списка обновления GUI игры.</summary>
    private static List<GUIComponent> Flatten(GUIComponent? root)
    {
        var list = new List<GUIComponent>();
        void Walk(GUIComponent c)
        {
            list.Add(c);
            foreach (var ch in c.Children) { if (ch != null) { Walk(ch); } }
        }
        if (root != null) { Walk(root); }
        return list;
    }

    /// <summary>Новое разрешение холста (из редактора: 3440×1440, 2560×1440, 1920×1080...).</summary>
    private void Resize(int w, int h)
    {
        try { DoResize(w, h); }
        catch (Exception e) { Plugin.Log("[UIDevTools] resize: " + e, true); throw; }
    }

    private void DoResize(int w, int h)
    {
        width = w; height = h;
        graphics.PreferredBackBufferWidth = w;
        graphics.PreferredBackBufferHeight = h;
        graphics.ApplyChanges();
        SetStatic(typeof(GameMain), "GraphicsWidth", w);
        SetStatic(typeof(GameMain), "GraphicsHeight", h);
        var cfg = GameSettings.CurrentConfig;
        cfg.Graphics.Width = w;
        cfg.Graphics.Height = h;
        SetConfigQuiet(cfg);
        GUIStyle.RecalculateSizeRestrictions();
        if (canvas != null)
        {
            canvas.RectTransform.NonScaledSize = new Point(w, h);
            ToxesFoxes.Baro.UiLayout.Force(canvas);
        }
        Plugin.Log($"[UIDevTools] canvas {w}x{h}", false);
    }

    // ------------------------------------------------------------------ кадр

    private static string? lastError;

    protected override void Update(GameTime gameTime)
    {
        try
        {
            Server.PumpMainThread();
            canvas?.UpdateManually((float)gameTime.ElapsedGameTime.TotalSeconds, alsoChildren: true, recursive: true);
            CrossThread.ProcessTasks();
        }
        catch (Exception e) { LogOnce("update", e); }
        base.Update(gameTime);
    }

    protected override void Draw(GameTime gameTime)
    {
        GraphicsDevice.SetRenderTarget(null);
        GraphicsDevice.Clear(Background);
        if (sb != null && canvas != null)
        {
            try
            {
                GraphicsDevice.ScissorRectangle = new Rectangle(0, 0, width, height);
                sb.Begin(SpriteSortMode.Deferred, BlendState.NonPremultiplied, GUI.SamplerState, null, GameMain.ScissorTestEnable);
                canvas.DrawManually(sb, alsoChildren: true, recursive: true);
                Frames.CaptureInGui(sb);   // снимки, поток и PNG элементов - той же дорогой, что в игре
                sb.End();
            }
            catch (Exception e)
            {
                LogOnce("draw", e);
                try { sb.End(); } catch { }
            }
        }
        base.Draw(gameTime);
    }

    private static void LogOnce(string where, Exception e)
    {
        string msg = $"[UIDevTools] {where}: {e.GetType().Name}: {e.Message}";
        if (msg == lastError) { return; }
        lastError = msg;
        Plugin.Log(msg + "\n" + e.StackTrace, true);
    }

    protected override void OnExiting(object sender, EventArgs args)
    {
        Server.Stop();
        base.OnExiting(sender, args);
    }
}
