-- Free Item Windows
--
-- Окна предметов (шкафы, сборщик, разборщик...) игра разрешает бросить, только если полоса для
-- перетаскивания (во всю ширину окна сверху) не задевает рамку ЛЮБОГО другого открытого окна,
-- и только внутри узкой области HUD. Из-за этого окно мигает красным и возвращается даже на,
-- казалось бы, свободном месте.
--
-- Мод: окно можно положить куда угодно на экране, запрещено лишь перекрыть другое окно больше чем
-- наполовину. Проверку игры (делегат ValidatePosition) отключаем и проверяем сами в момент, когда
-- окно отпустили: так не нужно превращать Lua-функцию в C#-делегат. Позиция запоминается,
-- слоты инвентарей перестраиваются под новое место - как у игры.
if SERVER then return end

local MOD_PATH = FIW_MOD_PATH   -- путь мода передаёт загрузчик Autorun/freeitemwindows.lua
local TAG = "[FreeItemWindows]"

-- журнал и в консоль, и в файл freeitemwindows.log в папке мода (чтобы разбирать без консоли)
local LOG_FILE = MOD_PATH and (tostring(MOD_PATH) .. "/freeitemwindows.log") or nil
local logLines = {}
local function log(msg, quiet)
    msg = tostring(msg)
    if not quiet then print(TAG .. " " .. msg) end
    if LOG_FILE == nil then return end
    logLines[#logLines + 1] = string.format("%.1f  %s", Timer.GetTime(), msg)
    if #logLines > 300 then table.remove(logLines, 1) end
    pcall(function() File.Write(LOG_FILE, table.concat(logLines, "\n") .. "\n") end)
end
log("старт, путь мода: " .. tostring(MOD_PATH))
local MAX_OVERLAP = 0.5   -- доля площади меньшего окна, которую можно перекрыть

local ok, err = pcall(function()
    local d = LuaUserData.RegisterType("Barotrauma.Items.Components.ItemComponent")
    LuaUserData.MakeFieldAccessible(d, "guiFrameDragHandle")
    LuaUserData.MakeFieldAccessible(d, "guiFrameUpdatePending")
    LuaUserData.RegisterType("Barotrauma.GUIDragHandle")
end)
if not ok then
    log("нет доступа к полям окон предметов, мод отключён: " .. tostring(err))
    return
end
-- Item.ActiveHUDs внутри - List<ItemComponent>; песочница сама этот тип не регистрирует,
-- и без регистрации цикл по нему молча не работает (это и ломало прошлую версию)
pcall(function() LuaUserData.RegisterType("System.Collections.Generic.List`1[Barotrauma.Items.Components.ItemComponent]") end)

local function toList(coll)
    local out = {}
    if coll == nil then return out end
    local okI = pcall(function() for x in coll do out[#out + 1] = x end end)
    if not okI or #out == 0 then
        -- запасной путь: Count + индексатор
        pcall(function()
            local n = tonumber(coll.Count) or 0
            for i = 0, n - 1 do out[#out + 1] = coll[i] end
        end)
    end
    return out
end

local function overlapRatio(a, b)
    local x0, y0 = math.max(a.X, b.X), math.max(a.Y, b.Y)
    local x1 = math.min(a.X + a.Width, b.X + b.Width)
    local y1 = math.min(a.Y + a.Height, b.Y + b.Height)
    if x1 <= x0 or y1 <= y0 then return 0 end
    local smaller = math.min(a.Width * a.Height, b.Width * b.Height)
    if smaller <= 0 then return 0 end
    return (x1 - x0) * (y1 - y0) / smaller
end

-- Ручка перетаскивания окна. Приватное поле guiFrameDragHandle видно только через тип ItemComponent,
-- а у фабрикатора, шкафа и т.п. в Lua свои типы - там поле не читается. Поэтому ищем ручку и среди
-- дочерних элементов окна: игра создаёт её прямо в GuiFrame на весь размер окна.
local function isDragHandle(x)
    if x == nil then return false end
    local okT, r = pcall(function() return LuaUserData.IsTargetType(x, "Barotrauma.GUIDragHandle") end)
    if okT and r ~= nil then return r == true end
    return tostring(x):find("GUIDragHandle", 1, true) ~= nil
end

local handleFoundBy = {}
local function findHandle(comp)
    local h = nil
    pcall(function() h = comp.guiFrameDragHandle end)
    if isDragHandle(h) then
        if not handleFoundBy.field then handleFoundBy.field = true log("ручка окна найдена через поле") end
        return h
    end
    local frame = comp.GuiFrame
    if frame == nil then return nil end
    -- у GUIComponent.GetChild есть обобщённая перегрузка GetChild<T>(), песочница путает её с GetChild(int);
    -- у RectTransform перегрузка одна
    local rt = frame.RectTransform
    local n = tonumber(rt.CountChildren) or 0
    for i = 0, n - 1 do
        local ch = rt.GetChild(i).GUIComponent
        if isDragHandle(ch) then
            if not handleFoundBy.child then handleFoundBy.child = true log("ручка окна найдена среди дочерних элементов") end
            return ch
        end
    end
    return nil
end

local function keyOf(comp)
    return tostring(comp.Item.ID) .. ":" .. tostring(comp.Name)
end

-- весь экран: конструктора Rectangle в песочнице нет - берём текущую область окна (структура
-- приходит копией), растягиваем её поля и записываем обратно
local function widenDragArea(handle)
    local r = handle.DragArea
    r.X, r.Y = 0, 0
    r.Width, r.Height = GameMain.GraphicsWidth, GameMain.GraphicsHeight
    handle.DragArea = r
end

local state = {}          -- ключ -> { handle, dragging, start }
local lastSelection = nil
local reported = {}

local function report(what, e)
    if reported[what] then return end
    reported[what] = true
    log("" .. what .. ": " .. tostring(e))
end

-- окно отпустили: проверяем перекрытие, сохраняем позицию или возвращаем назад
local function onDrop(comp, st, huds)
    local me = comp.GuiFrame.Rect
    local myItem = comp.Item.ID
    for _, other in ipairs(huds) do
        -- окна того же предмета (ячейки ввода/вывода фабрикатора и т.п.) - его часть, не соседи
        -- и окна без своей ручки - встроенные части другого окна (ячейки фабрикатора висят невидимыми
        -- рамками на старом месте), с ними не сравниваем
        if other.Item.ID ~= myItem and other.GuiFrame ~= nil and other.CanBeSelected and other.GuiFrame.Visible
            and findHandle(other) ~= nil then
            local r = overlapRatio(me, other.GuiFrame.Rect)
            if r > MAX_OVERLAP then
                log("вернул " .. tostring(comp.Name) .. ": перекрывает " .. tostring(other.Item.Name) .. " на " .. math.floor(r * 100) .. "%", true)
                comp.GuiFrame.RectTransform.ScreenSpaceOffset = st.start
                pcall(function() comp.GuiFrame.Flash() end)
                return
            end
        end
    end
    log("оставил " .. tostring(comp.Name) .. " на " .. tostring(comp.GuiFrame.RectTransform.ScreenSpaceOffset), true)
    for _, other in ipairs(huds) do
        pcall(function() other.Inventory.CreateSlots() end)
    end
    comp.GuiFrameOffset = comp.GuiFrame.RectTransform.ScreenSpaceOffset
    -- флаг заставляет игру записать позицию в свойства предмета (сохранится с лодкой);
    -- если поле не читается у этого типа - позиция всё равно держится до конца раунда
    pcall(function() comp.guiFrameUpdatePending = true end)
end

---------------------------------------------------------------- сонар навигационного терминала
-- У сонара и руля окна заданы с draggable="false": ручки нет, а на 21:9 доли ширины экрана
-- растаскивают их. Добавляем свою ручку (стандартный значок игры) в левый верхний угол круга.
-- Тянется окно сонара, окно руля (правые панели) едет следом. Позиция - по типу терминала,
-- в sonar_positions.txt. Двойной клик по ручке - вернуть на место.
local SONAR_FILE = MOD_PATH and (tostring(MOD_PATH) .. "/sonar_positions.txt") or nil
local sonarPos = {}       -- идентификатор предмета -> { x, y }
local sonarDragging = false
local GRIP = "FIW_sonar_grip"

pcall(function()
    local d = LuaUserData.RegisterType("Barotrauma.Items.Components.Sonar")
    LuaUserData.MakeFieldAccessible(d, "sonarView")
end)

local function loadSonarPos()
    sonarPos = {}
    if SONAR_FILE == nil then return end
    pcall(function()
        if not File.Exists(SONAR_FILE) then return end
        for line in tostring(File.Read(SONAR_FILE)):gmatch("[^\r\n]+") do
            local id, x, y = line:match("^(%S+)%s+(%-?%d+)%s+(%-?%d+)$")
            if id then sonarPos[id] = { tonumber(x), tonumber(y) } end
        end
    end)
end

local function saveSonarPos()
    if SONAR_FILE == nil then return end
    local lines = {}
    for id, p in pairs(sonarPos) do lines[#lines + 1] = id .. " " .. p[1] .. " " .. p[2] end
    table.sort(lines)
    pcall(function() File.Write(SONAR_FILE, table.concat(lines, "\n") .. "\n") end)
end
loadSonarPos()

local function findGrip(parent)
    local rt = parent.RectTransform
    for i = 0, (tonumber(rt.CountChildren) or 0) - 1 do
        local ch = rt.GetChild(i).GUIComponent
        if ch ~= nil and ch.UserData == GRIP then return ch end
    end
    return nil
end

-- и само смещение, и сохраняемое свойство: игра при пересоздании окна ставит GuiFrameOffset
local function setOffset(comp, x, y)
    local p = Point(x, y)
    comp.GuiFrame.RectTransform.ScreenSpaceOffset = p
    comp.GuiFrameOffset = p
end

local function handleSonar(sel, huds)
    local sonar, steering = nil, nil
    for _, c in ipairs(huds) do
        if c.Item.ID == sel.ID and c.GuiFrame ~= nil then
            local n = tostring(c.Name)
            if n == "Sonar" then sonar = c elseif n == "Steering" then steering = c end
        end
    end
    if sonar == nil then return end
    if findHandle(sonar) ~= nil then return end      -- у этого сонара своя ручка игры
    -- Ручка - в окне руля, если он есть: оно того же размера, лежит поверх окна сонара и забирает мышь
    -- (в окне сонара ручка не ловила клики). Тянется всё равно окно сонара, руль едет следом.
    local sonarView = nil
    pcall(function() sonarView = sonar.sonarView end)
    local host = (steering ~= nil and steering.GuiFrame) or sonarView or sonar.GuiFrame
    local ident = tostring(sel.Prefab.Identifier)

    -- ручка прошлой версии в круге сонара - убрать
    if sonarView ~= nil and steering ~= nil and steering.GuiFrame ~= nil then   -- (сравнение объектов через ~= в песочнице ненадёжно)
        local old = findGrip(sonarView)
        if old ~= nil then pcall(function() old.RectTransform.Parent = nil end) end
    end

    local grip = findGrip(host)
    if grip == nil then
        local size = GUI.IntScale(40)
        grip = GUI.DragHandle(GUI.RectTransform(Point(size, size), host.RectTransform, GUI.Anchor.TopLeft), sonar.GuiFrame.RectTransform, "GUIDragIndicator")
        grip.UserData = GRIP
        grip.ToolTip = "Тяни - передвинуть сонар вместе с рулём. Двойной клик - вернуть на место"
        local saved = sonarPos[ident]
        if saved ~= nil then setOffset(sonar, saved[1], saved[2]) end
        log("ручка сонара добавлена: " .. ident, true)
    end

    local off = sonar.GuiFrame.RectTransform.ScreenSpaceOffset
    -- правые панели руля - отдельное окно того же размера: держим его на том же смещении
    if steering ~= nil then
        local so = steering.GuiFrame.RectTransform.ScreenSpaceOffset
        if so.X ~= off.X or so.Y ~= off.Y then setOffset(steering, off.X, off.Y) end
    end

    local dragging = grip.Dragging == true
    if sonarDragging and not dragging then
        sonar.GuiFrameOffset = off
        sonarPos[ident] = { off.X, off.Y }
        saveSonarPos()
        log("сонар " .. ident .. " поставлен на " .. off.X .. "," .. off.Y, true)
    end
    sonarDragging = dragging

    if not dragging and PlayerInput.DoubleClicked() then
        local m, r = PlayerInput.MousePosition, grip.Rect
        if m.X >= r.X and m.X <= r.X + r.Width and m.Y >= r.Y and m.Y <= r.Y + r.Height then
            setOffset(sonar, 0, 0)
            if steering ~= nil then setOffset(steering, 0, 0) end
            sonarPos[ident] = nil
            saveSonarPos()
            log("сонар " .. ident .. " возвращён на место", true)
        end
    end
end

Hook.Add("think", "FreeItemWindows.think", function()
    local c = Character.Controlled
    local sel = c and c.SelectedItem
    local selId = sel and sel.ID or nil
    if selId ~= lastSelection then
        -- новое окно/набор окон: окна могли пересоздаться
        lastSelection = selId
        state = {}
    end
    if sel == nil then return end

    local okT, e = pcall(function()
        local huds = toList(sel.ActiveHUDs)
        if not state.__logged then
            state.__logged = true
            local names = {}
            for _, h in ipairs(huds) do
                local hd = nil
                pcall(function() hd = findHandle(h) end)
                names[#names + 1] = tostring(h.Name) .. (h.GuiFrame and "" or "(без окна)") .. (hd and "+ручка" or "-ручки")
            end
            log("выбран " .. tostring(sel.Name) .. ", окон " .. #huds .. ": " .. table.concat(names, ", "), true)
        end
        if #huds == 0 then report("окна предмета не читаются", "ActiveHUDs пуст") return end
        local okS, eS = pcall(handleSonar, sel, huds)
        if not okS then report("сонар", eS) end
        for _, comp in ipairs(huds) do
            local handle = comp.GuiFrame ~= nil and findHandle(comp) or nil
            if handle ~= nil then
                local key = keyOf(comp)
                local st = state[key]
                if st == nil then
                    st = { dragging = false, start = comp.GuiFrame.RectTransform.ScreenSpaceOffset }
                    state[key] = st
                end
                -- без проверки игры и по всему экрану; ставим каждый кадр: окно могли пересоздать,
                -- а сравнивать объекты через == в песочнице ненадёжно
                if not st.dragging then
                    local okP, eP = pcall(function()
                        handle.ValidatePosition = nil
                    end)
                    if not okP then report("не удалось снять ограничения окна", eP) end
                end
                local dragging = handle.Dragging
                if dragging ~= st.dragging then
                    local vp = "?"
                    pcall(function() vp = tostring(handle.ValidatePosition) end)
                    log((dragging and "тащу " or "отпустил ") .. tostring(comp.Name) .. ", проверка игры: " .. vp
                        .. ", смещение " .. tostring(comp.GuiFrame.RectTransform.ScreenSpaceOffset), true)
                end
                if dragging and not st.dragging then
                    -- позиция до начала перетаскивания: dragStart ставится в том же кадре, окно ещё не сдвинуто
                    st.start = comp.GuiFrame.RectTransform.ScreenSpaceOffset
                elseif not dragging and st.dragging then
                    onDrop(comp, st, huds)
                end
                st.dragging = dragging
            end
        end
    end)
    if not okT then report("ошибка", e) end
end)

log("загружен: окна предметов можно ставить по всему экрану (перекрытие до " .. math.floor(MAX_OVERLAP * 100) .. "%)")
