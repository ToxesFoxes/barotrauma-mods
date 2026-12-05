-- Складской терминал + метки зон
--
-- tf_storageterminal в руке:
--   слева нативная мини-карта в режиме поиска предметов,
--   справа окно терминала: вкладки «Хранилища» / «Сводка» / «Метки», поиск, дерево содержимого.
--   Клик по хранилищу: бирюзовый пульс на мини-карте ровно на нём + линия и рамка в мире.
--   Клик по предмету: нативный поиск по нему (красные пульсы на всех местах).
-- tf_zonemarker в руке: справа поле для текста таблички.
-- Вкладка «Списки»: свои списки (строгие - по варианту, нестрогие - по типу), цены, желаемое количество.
if SERVER then return end

local MOD_PATH = ...   -- LuaCs передаёт путь мода первым аргументом автозапуска

LuaUserData.RegisterType("Barotrauma.Items.Components.ItemLabel")

local ST = {}
ST.TERMINAL = "tf_storageterminal"
ST.MARKER = "tf_zonemarker"
ST.VIEW_REFRESH = 0.5     -- секунд между обновлениями списка (расстояния, порядок)
ST.ITEM_RESCAN = 8        -- секунд между полными обходами всех предметов (поиск хранилищ и табличек)
ST.NODE_RESCAN = 2        -- секунд между пересборками содержимого найденных хранилищ
ST.ITEM_BUDGET = 300      -- предметов из Item.ItemList за кадр
ST.NODE_BUDGET = 4        -- хранилищ за кадр при сборке содержимого (запасной путь без сопрограмм)
ST.SLICE_MS = 4           -- мс за кадр на сборку содержимого (большие шкафы - по частям через сопрограмму)
ST.FULL_NODES = 30        -- секунд между полными пересборками; между ними - только изменённые хранилища
ST.SLICE = { on = false, deadline = 0, ok = coroutine ~= nil and os ~= nil and os.clock ~= nil }
ST.ZONE_RADIUS = 1200     -- игровых единиц (12 м): метка из соседнего отсека, но рядом
ST.HIGHLIGHT_MS = 6000
ST.MAX_DEPTH = 6

local C = {
    accent = Color(110, 235, 190, 255),
    accentDim = Color(110, 235, 190, 110),
    zone = Color(255, 205, 95, 255),
    price = Color(240, 200, 110, 255),
    listed = Color(255, 175, 90, 255),
    text = Color(220, 228, 224, 255),
    muted = Color(140, 158, 152, 255),
    leaf = Color(196, 206, 201, 255),
    good = Color(120, 220, 120, 255),
    warn = Color(240, 190, 80, 255),
    bad = Color(235, 95, 80, 255),
    shadow = Color(0, 0, 0, 170),
}

-- цвета качества как у игры (GUIStyle.ItemQualityColor*): 0 обычное, 1 хорошее, 2 отличное, 3 шедевр
local QUALITY = {
    [1] = { color = Color(144, 238, 144, 255), name = "хорошее" },
    [2] = { color = Color(173, 216, 230, 255), name = "отличное" },
    [3] = { color = Color(147, 112, 219, 255), name = "шедевр" },
}

-- компоненты, по которым контейнер считается машиной, а не складом
local MACHINE = {
    Reactor = true, Turret = true, Fabricator = true, Deconstructor = true,
    OxygenGenerator = true, Engine = true, Pump = true, Steering = true,
    Sonar = true, PowerContainer = true, MiniMap = true, ElectricalDischarger = true,
    Door = true, DockingPort = true, RangedWeapon = true, MeleeWeapon = true,
    RepairTool = true, Throwable = true, Wearable = true, Projectile = true,
    GeneticMaterial = true, Controller = true, Scanner = true,
}

-- Pickable и его наследники: без них предмет нельзя взять (так же решает нативный поиск)
local PICKABLE = {
    Pickable = true, Holdable = true, Wearable = true, MeleeWeapon = true, RangedWeapon = true,
    RepairTool = true, Throwable = true, LevelResource = true, IdCard = true,
}

---------------------------------------------------------------- доступ к нативной мини-карте

local MM_OK = pcall(function()
    local d = LuaUserData.RegisterType("Barotrauma.Items.Components.MiniMap")
    for _, f in ipairs({ "miniMapFrame", "electricalFrame", "zoom", "searchBar", "searchedPrefab", "MiniMapBlips" }) do
        LuaUserData.MakeFieldAccessible(d, f)
    end
    LuaUserData.MakeMethodAccessible(d, "SearchItems")
end)
if not MM_OK then print("[StorageTerminal] нет доступа к мини-карте, пульсы на карте отключены") end

---------------------------------------------------------------- утилиты

local function each(coll)
    if coll == nil then return function() return nil end end
    if type(coll) == "table" then
        local k, v
        return function()
            k, v = next(coll, k)
            return v
        end
    end
    return coll
end

-- в MoonSharp строки .NET-овские, string.lower понижает и кириллицу
local function lower(s)
    return string.lower(tostring(s or ""))
end

local function screenWidth()
    if GUI.IsUltrawide then
        return math.floor(GUI.UIWidth * GUI.RelativeHorizontalAspectRatio + 0.5)
    end
    return GUI.UIWidth
end

local function stretchToScreen(rt)
    local full, cur = screenWidth(), rt.Rect.Width
    if cur > 0 and math.abs(cur - full) > 2 then
        local rel = rt.RelativeSize
        rt.RelativeSize = Vector2(rel.X * full / cur, rel.Y)
    end
end

local function sameItem(a, b)
    if a == nil or b == nil then return a == b end
    return a.ID == b.ID
end

local function idOf(item)
    return tostring(item.Prefab.Identifier)
end

local function hasComponent(item, name)
    for c in each(item.Components) do
        if c.Name == name then return c end
    end
    return nil
end

local function anyComponent(item, set)
    for c in each(item.Components) do
        if set[c.Name] then return true end
    end
    return false
end

-- Проверки по составу компонентов зависят только от типа предмета: кэшируем по идентификатору,
-- чтобы не перебирать Components у тысяч предметов каждый раз (каждое обращение к игре из Lua дорогое).
local machineCache, pickableCache = {}, {}

local function isMachine(item)
    local id = tostring(item.Prefab.Identifier)
    local v = machineCache[id]
    if v == nil then
        v = anyComponent(item, MACHINE)
        machineCache[id] = v
    end
    return v
end

local function safe(f, default)
    local ok, v = pcall(f)
    if ok then return v end
    return default
end

-- Свойство компонента по имени, даже если тип компонента из чужой сборки (его нельзя зарегистрировать в песочнице).
-- Читаем через игровой словарь SerializableProperties; песочница сама не регистрирует этот тип словаря,
-- поэтому регистрируем его (System.Collections.* разрешено) и пробуем несколько способов.
pcall(function() LuaUserData.RegisterType("Barotrauma.SerializableProperty") end)
for _, name in ipairs({
    "System.Collections.Generic.Dictionary`2[Barotrauma.Identifier,Barotrauma.SerializableProperty]",
    "System.Collections.Generic.Dictionary`2+ValueCollection[Barotrauma.Identifier,Barotrauma.SerializableProperty]",
    "System.Collections.Generic.KeyValuePair`2[Barotrauma.Identifier,Barotrauma.SerializableProperty]",
}) do
    pcall(function() LuaUserData.RegisterType(name) end)
end

local propMethod = nil       -- какой способ сработал (для отчёта в консоль)
local propReported = {}

-- Значение подходит, если это не игровой объект: у компонента чужого типа MoonSharp на comp[name]
-- может вернуть что-то своё (в игре вернул сам ящик «Item Box (ID: …)» вместо числа).
local function plausible(v, kind)
    if v == nil then return false end
    if kind == "number" then return tonumber(v) ~= nil end
    return not tostring(v):find("%(ID: ?%d+%)")
end

local function readProp(comp, name, kind)
    local lname = lower(name)
    -- 1) индексом словаря свойств по Identifier (он регистронезависимый)
    local v = safe(function()
        local p = comp.SerializableProperties[Identifier(lname)]
        return p and p.GetValue(comp)
    end)
    if plausible(v, kind) then propMethod = propMethod or "index" return v end
    -- 2) перебором значений словаря
    v = safe(function()
        for p in comp.SerializableProperties.Values do
            if lower(p.Name) == lname then return p.GetValue(comp) end
        end
    end)
    if plausible(v, kind) then propMethod = propMethod or "values" return v end
    -- 3) перебором пар словаря
    v = safe(function()
        for kv in comp.SerializableProperties do
            if lower(tostring(kv.Key)) == lname then return kv.Value.GetValue(comp) end
        end
    end)
    if plausible(v, kind) then propMethod = propMethod or "pairs" return v end
    -- 4) напрямую - только если результат похож на правду
    v = safe(function() return comp[name] end)
    if plausible(v, kind) then propMethod = propMethod or "direct" return v end
    if not propReported[lname] then
        propReported[lname] = true
        print("[StorageTerminal] не удалось прочитать свойство " .. name .. " у " .. tostring(comp.Name))
    end
    return nil
end

---------------------------------------------------------------- списки предметов

-- Списки предметов. Хранятся в lists.txt в папке мода, общие для всех кампаний.
-- Формат строк:
--   "list<TAB>имя<TAB>strict=1,prices=1,targets=0"      (настройки необязательны)
--   "item<TAB>имя списка<TAB>запись<TAB>желаемое"        (желаемое необязательно)
-- Запись - тип целиком ("oxygentank") или точный вариант ("oxygentank#0#94").
local Lists = { order = {}, sets = {}, targets = {}, opts = {}, version = 0 }
Lists.DEFAULT = "На продажу"
local LISTS_FILE = MOD_PATH and (tostring(MOD_PATH) .. "/lists.txt") or nil

-- strict:  Ctrl+клик добавляет точный вариант (качество + прочность), иначе тип целиком
-- prices:  показывать цены и кому выгоднее продать
-- targets: желаемое количество у каждой записи, нехватка - вверху списка
local function defaultOpts(name)
    if name == Lists.DEFAULT then return { strict = true, prices = true, targets = false } end
    return { strict = false, prices = false, targets = true }
end

function Lists.ensure(name)
    if Lists.sets[name] == nil then
        Lists.sets[name] = {}
        Lists.targets[name] = {}
        Lists.opts[name] = defaultOpts(name)
        table.insert(Lists.order, name)
    end
end

function Lists.opt(name)
    Lists.ensure(name)
    return Lists.opts[name]
end

function Lists.save()
    if LISTS_FILE == nil then return end
    local lines = {}
    for _, name in ipairs(Lists.order) do
        local o = Lists.opts[name]
        lines[#lines + 1] = string.format("list\t%s\tstrict=%d,prices=%d,targets=%d", name,
            o.strict and 1 or 0, o.prices and 1 or 0, o.targets and 1 or 0)
        local ids = {}
        for id in pairs(Lists.sets[name]) do ids[#ids + 1] = id end
        table.sort(ids)
        for _, id in ipairs(ids) do
            local t = Lists.targets[name][id]
            lines[#lines + 1] = "item\t" .. name .. "\t" .. id .. (t and ("\t" .. t) or "")
        end
    end
    local ok, err = pcall(function() File.Write(LISTS_FILE, table.concat(lines, "\n") .. "\n") end)
    if not ok then print("[StorageTerminal] не удалось сохранить списки: " .. tostring(err)) end
end

function Lists.load()
    Lists.order, Lists.sets, Lists.targets, Lists.opts = {}, {}, {}, {}
    local ok, text = pcall(function()
        if LISTS_FILE ~= nil and File.Exists(LISTS_FILE) then return File.Read(LISTS_FILE) end
        return nil
    end)
    if ok and text ~= nil then
        for line in tostring(text):gmatch("[^\r\n]+") do
            local kind, a, b = line:match("^(%a+)\t([^\t]*)\t?(.*)$")
            if kind == "list" and a ~= "" then
                Lists.ensure(a)
                for k, v in tostring(b):gmatch("(%a+)=(%d)") do
                    if Lists.opts[a][k] ~= nil then Lists.opts[a][k] = (v == "1") end
                end
            elseif kind == "item" and a ~= "" and b ~= "" then
                Lists.ensure(a)
                local entry, tgt = b:match("^([^\t]+)\t?(%d*)")
                if entry ~= nil then
                    Lists.sets[a][entry] = true
                    if tgt ~= nil and tgt ~= "" then Lists.targets[a][entry] = tonumber(tgt) end
                end
            end
        end
    end
    Lists.ensure(Lists.DEFAULT)
end

local function listsChanged()
    Lists.version = Lists.version + 1
    Lists.save()
end

function Lists.remove(name, entry)
    Lists.ensure(name)
    Lists.sets[name][entry] = nil
    Lists.targets[name][entry] = nil
    listsChanged()
end

-- n = nil или 0: без желаемого количества
function Lists.setTarget(name, entry, n)
    Lists.ensure(name)
    if not Lists.sets[name][entry] then return end
    if n ~= nil and n <= 0 then n = nil end
    if Lists.targets[name][entry] == n then return end
    Lists.targets[name][entry] = n
    listsChanged()
end

function Lists.delete(name)
    if Lists.sets[name] == nil or #Lists.order <= 1 then return false end
    Lists.sets[name], Lists.targets[name], Lists.opts[name] = nil, nil, nil
    for i, n in ipairs(Lists.order) do
        if n == name then table.remove(Lists.order, i) break end
    end
    listsChanged()
    return true
end

local variantLabel

-- Запись списка - либо тип целиком ("oxygentank", старые записи), либо точный вариант
-- "oxygentank#0#94" (тип#качество#процент прочности, 100 - полный/без прочности).
local function identOfKey(key)
    return (tostring(key):match("^([^#]+)")) or tostring(key)
end

-- подпись варианта для названия: " (хорошее, 94%)"; пусто для обычного полного
variantLabel = function(vkey)
    local q, band = tostring(vkey):match("^[^#]+#(%-?%d+)#(%d+)$")
    q, band = tonumber(q), tonumber(band)
    local parts = {}
    if q ~= nil and q > 0 and QUALITY[q] then parts[#parts + 1] = lower(QUALITY[q].name) end
    if band ~= nil and band < 100 then parts[#parts + 1] = band .. "%" end
    if #parts == 0 then return "" end
    return " (" .. table.concat(parts, ", ") .. ")"
end

-- в списке ли: сам вариант или его тип целиком
function Lists.has(name, ident, vkey)
    local s = Lists.sets[name]
    if s == nil then return false end
    return s[ident] == true or (vkey ~= nil and s[vkey] == true)
end

-- Ctrl+клик: уже есть тип целиком или этот вариант - убрать; иначе добавить
-- точный вариант (строгий список) или тип целиком (нестрогий)
function Lists.toggle(name, ident, vkey)
    Lists.ensure(name)
    local s, t = Lists.sets[name], Lists.targets[name]
    local added
    if s[ident] then
        s[ident], t[ident] = nil, nil
        added = false
    elseif vkey ~= nil and s[vkey] then
        s[vkey], t[vkey] = nil, nil
        added = false
    else
        local k = (Lists.opts[name].strict and vkey) or ident
        s[k] = true
        added = true
    end
    listsChanged()
    return added
end

Lists.load()
StorageLists = Lists   -- общий доступ для других модов (например, Analyze Item)

---------------------------------------------------------------- цены и продажа

-- магазины, которые встречаются в ванилле; запасной путь, если словарь Stores не читается из Lua
local KNOWN_STORES = {
    merchantoutpost = "Аванпост", merchantcity = "Город", merchantresearch = "Исследования",
    merchantmilitary = "Военные", merchantmine = "Шахта", merchantengineering = "Инженерия",
    merchantmedical = "Медицина", merchantarmory = "Оружейник", merchantclown = "Клоуны",
    merchanthusk = "Хаскопоклонники", merchantnone = "Торговец",
}

local basePriceCache = {}

local function basePrice(prefab)
    local id = tostring(prefab.Identifier)
    local v = basePriceCache[id]
    if v == nil then
        local ok, p = pcall(function() return prefab.DefaultPrice and prefab.DefaultPrice.Price end)
        v = (ok and type(p) == "number") and p or false
        basePriceCache[id] = v
    end
    return v or nil
end

-- может ли магазин купить этот экземпляр (правила CargoManager.GetSellableItemsFromSub)
local function sellReason(item)
    local ok, reason = pcall(function()
        local p = item.Prefab
        if not p.CanBeSold then return "нет цены" end
        if item.DisallowSelling then return "запрещено" end
        if item.SpawnedInNonPlayerOutpostOrSubmarine and not item.AllowSellingIfSpawnedInCurrentOutpost then return "краденое" end
        if not p.AllowSellingWhenBroken and item.ConditionPercentage < 90 then return "сломано" end
        return nil
    end)
    if ok then return reason end
    return nil
end

local function storeName(id)
    id = tostring(id)
    local ok, name = pcall(function()
        local s = TextManager.Get("storename." .. id)
        if s ~= nil and s.Loaded then return tostring(s) end
        return nil
    end)
    if ok and name ~= nil and name ~= "" then return name end
    return KNOWN_STORES[string.lower(id)] or id
end

-- магазины аванпоста, у которого стоим: { {id, name, store, balance} } или nil
local function currentStores()
    local atOutpost = safe(function() return Level.IsLoadedFriendlyOutpost end, false)
    if not atOutpost then return nil end
    local loc = safe(function() return Game.GameSession.Map.CurrentLocation end)
    if loc == nil then return nil end
    local list = {}
    local okEnum = pcall(function()
        for kv in loc.Stores do
            local store = kv.Value
            if store ~= nil then
                list[#list + 1] = { id = tostring(store.Identifier), store = store }
            end
        end
    end)
    if not okEnum or #list == 0 then
        list = {}
        for id in pairs(KNOWN_STORES) do
            local store = safe(function() return loc.GetStore(id) end)
            if store ~= nil then list[#list + 1] = { id = id, store = store } end
        end
    end
    for _, s in ipairs(list) do
        s.name = storeName(s.id)
        s.balance = safe(function() return s.store.Balance end)
        s.prices = {}
    end
    table.sort(list, function(a, b) return a.name < b.name end)
    if #list == 0 then return nil end
    return list
end

local function storePrice(s, prefab)
    local id = tostring(prefab.Identifier)
    local p = s.prices[id]
    if p == nil then
        p = safe(function() return s.store.GetAdjustedItemSellPrice(prefab) end) or false
        s.prices[id] = p
    end
    return p or nil
end

local function money(n)
    if n == nil then return "-" end
    local s = tostring(math.floor(n + 0.5))
    local out = s:reverse():gsub("(%d%d%d)", "%1 "):reverse():gsub("^ ", "")
    return out .. " мк"
end

local function dist(a, b)
    local dx, dy = a.X - b.X, a.Y - b.Y
    return math.sqrt(dx * dx + dy * dy)
end

local function meters(units)
    return string.format("%d м", math.floor(units / 100 + 0.5))
end

local function hullName(hull)
    if hull == nil then return "" end
    local n = tostring(hull.DisplayName or "")
    if n == "" then n = tostring(hull.RoomName or "") end
    return n
end

local function labelText(marker)
    local l = hasComponent(marker, "ItemLabel")
    if l == nil then return "" end
    return tostring(l.Text or "")
end

local function setLabelText(marker, text)
    local l = hasComponent(marker, "ItemLabel")
    if l ~= nil then l.Text = text end
end

local function heldMode()
    local c = Character.Controlled
    if c == nil or c.IsDead then return nil end
    for it in each(c.HeldItems) do
        local id = idOf(it)
        if id == ST.TERMINAL then return "terminal", it end
        if id == ST.MARKER then return "marker", it end
    end
    return nil
end

local highlighted = {}

local function unhighlight(item)
    if item ~= nil and not item.Removed then
        item.ExternalHighlight = false
        item.HighlightColor = nil
    end
end

local function highlight(item)
    item.ExternalHighlight = true
    item.HighlightColor = C.accent
    highlighted[item.ID] = item
    Timer.Wait(function()
        if highlighted[item.ID] == item then highlighted[item.ID] = nil end
        unhighlight(item)
    end, ST.HIGHLIGHT_MS)
end

local function isWhite(c)
    return c == nil or (c.R >= 250 and c.G >= 250 and c.B >= 250)
end

local function iconOf(prefab)
    local s = prefab.InventoryIcon
    if s ~= nil then return s, prefab.InventoryIconColor end
    return prefab.Sprite, prefab.SpriteColor
end

local function condColor(p)
    if p >= 70 then return C.good elseif p >= 30 then return C.warn end
    return C.bad
end

---------------------------------------------------------------- что игрок реально может открыть

-- контейнер, который игрок может открыть руками
local function isAccessibleContainer(item)
    if safe(function() return item.NonInteractable end) then return false end
    if safe(function() return item.IsHidden end) then return false end
    for c in each(item.Components) do
        if c.Name == "ItemContainer" then
            local ok = safe(function() return c.DrawInventory and c.AllowAccess and not c.AccessOnlyWhenBroken end, true)
            if ok then return true end
        end
    end
    return false
end

local function isPickable(item)
    local id = tostring(item.Prefab.Identifier)
    local v = pickableCache[id]
    if v == nil then
        v = anyComponent(item, PICKABLE)
        pickableCache[id] = v
    end
    return v
end

-- содержимое, которое видно и можно взять (правила нативного поиска MiniMap.VisibleOnItemFinder)
-- ящики Item IO (компонент ConditionStorage) прячут свой инвентарь, но их содержимое настоящее
local itemBoxCache = {}

local function isItemBox(item)
    if item == nil then return false end
    local id = tostring(item.Prefab.Identifier)
    local v = itemBoxCache[id]
    if v == nil then
        v = hasComponent(item, "ConditionStorage") ~= nil
        itemBoxCache[id] = v
    end
    return v
end

local function isVisibleContent(item)
    if item.NonInteractable or item.IsHidden then return false end
    if not isPickable(item) then return false end
    local inv = item.ParentInventory
    if inv == nil then return true end
    local ic = inv.Container
    if ic == nil then return true end
    if ic.DrawInventory and ic.AllowAccess then return true end
    return isItemBox(safe(function() return inv.Owner end))
end

---------------------------------------------------------------- сбор данных

-- «Своя лодка»: всегда показывать свою подлодку, даже стоя на аванпосте или чужом судне
-- (значение берётся из Settings.ownSub после загрузки настроек)
local forceOwnSub = true

local function currentSub()
    if forceOwnSub and Submarine.MainSub ~= nil then return Submarine.MainSub end
    local c = Character.Controlled
    if c ~= nil and c.Submarine ~= nil then return c.Submarine end
    return Submarine.MainSub
end

-- учёт «купит ли магазин»: sellable - сколько можно продать, bad[причина] - сколько нельзя и почему
local function addBad(dst, reason, count)
    if reason == nil then return end
    dst.bad = dst.bad or {}
    dst.bad[reason] = (dst.bad[reason] or 0) + count
end

local function mergeBad(dst, src)
    if src.bad == nil then return end
    for reason, n in pairs(src.bad) do addBad(dst, reason, n) end
end

-- Ступень прочности/заряда/износа для группировки: целый процент, полные (>=99.5) и без прочности - 100.
-- Предметы с разной прочностью идут разными строками (баллон 37% отдельно от полного).
local function condBand(condition)
    if condition == nil or condition ~= condition or condition >= 99.5 then return 100 end
    if condition < 0 then return 0 end
    return math.floor(condition + 0.5)
end

local function leafKey(ident, quality, condition)
    return ident .. "#" .. quality .. "#" .. condBand(condition)
end

local function itemCond(item)
    if item.MaxCondition > 0 then return item.ConditionPercentage end
    return nil
end

-- «Группировать предметы»: выкл - каждый предмет и контейнер отдельной строкой (значение из Settings.groupItems)
local groupItems = true

-- номер ячейки предмета в его контейнере (1..), nil - не в контейнере
local function slotIndex(it)
    if it == nil then return nil end
    local inv = it.ParentInventory
    if inv == nil then return nil end
    local i = safe(function() return inv.FindIndex(it) end)
    if i == nil or i < 0 then return nil end
    return i + 1
end

local function addLeaf(node, groups, prefab, name, quality, count, condition, reason, it)
    local key = leafKey(tostring(prefab.Identifier), quality, condition)
    -- gkey - ключ строки: без группировки у каждого предмета свой; key - вариант (для списков и сводки)
    local gkey = (not groupItems and it ~= nil) and (key .. "@" .. it.ID) or key
    local g = groups[gkey]
    if g == nil then
        g = { key = key, gkey = gkey, name = name, prefab = prefab, quality = quality, band = condBand(condition),
            count = 0, cond = 0, condN = 0, condMin = 101, sellable = 0 }
        g.lname = lower(name)
        groups[gkey] = g
        table.insert(node.leaves, g)
    end
    g.count = g.count + count
    -- сами предметы (для переноса); запас ящиков Item IO - только число, ссылок нет
    if it ~= nil then
        g.items = g.items or {}
        table.insert(g.items, it)
    end
    if reason == nil then g.sellable = g.sellable + count else addBad(g, reason, count) end
    if condition ~= nil then
        g.cond = g.cond + condition * count
        g.condN = g.condN + count
        if condition < g.condMin then g.condMin = condition end
    end
    node.total = node.total + count
end

-- ItemBox (Item IO Framework): в слоте лежит часть стопки, остальное хранится числом в ConditionStorage
local function itemBoxExtra(item)
    local cs = hasComponent(item, "ConditionStorage")
    if cs == nil then return nil end
    local raw = readProp(cs, "currentItemCount", "number")
    local count = tonumber(raw) or 0
    -- отчёт по первым трём непустым ящикам: сколько в слоте и сколько прочитано запаса
    propReported.boxes = propReported.boxes or 0
    if propReported.boxes < 3 then
        local inSlot = 0
        pcall(function() for _ in item.ContainedItems do inSlot = inSlot + 1 end end)
        if inSlot > 0 or count > 0 then
            propReported.boxes = propReported.boxes + 1
            print(string.format("[StorageTerminal] ItemBox %s: в слоте %d, запас %s (способ %s), тип %s",
                tostring(item.ID), inSlot, tostring(raw), tostring(propMethod), tostring(readProp(cs, "ItemIdentifier"))))
        end
    end
    if count <= 0 then return nil end
    local ident = tostring(readProp(cs, "ItemIdentifier") or "")
    local quality = tonumber(readProp(cs, "QualityStacked", "number")) or 0
    local cond = tonumber(readProp(cs, "ConditionStacked", "number"))
    if cond ~= nil and cond ~= cond then cond = nil end   -- NaN
    return { count = count, ident = ident, quality = quality, cond = cond }
end

local mergeNodes
local buildNode

-- Один предмет внутри узла: контейнер с видимым содержимым становится подузлом, остальное - листом.
-- (используется и для содержимого хранилищ, и для предметов на полу)
local function addChild(node, groups, subs, child, depth)
    -- время кадра вышло - отдать управление, продолжим в следующем кадре (только внутри сопрограммы сборки)
    if ST.SLICE.on and os.clock() * 1000 > ST.SLICE.deadline then coroutine.yield() end
    -- узлом становится только то, в чём есть что-то видимое (топливный стержень со скрытым снарядом остаётся листом)
    local inner = depth < ST.MAX_DEPTH and child.OwnInventory ~= nil
        and (safe(function()
            for x in each(child.ContainedItems) do
                if isVisibleContent(x) then return true end
            end
            return false
        end, false) or itemBoxExtra(child) ~= nil)
    if inner then
        table.insert(subs, buildNode(child, depth + 1))
    else
        local condition = itemCond(child)
        addLeaf(node, groups, child.Prefab, tostring(child.Name), child.Quality, 1, condition, sellReason(child), child)
    end
end

-- Дерево: предметы с непустым инвентарём становятся узлами, остальные группируются по типу и качеству.
function buildNode(item, depth)
    local selfReason = sellReason(item)
    local band = condBand(safe(function() return itemCond(item) end))
    local node = { item = item, items = { item }, count = 1, name = tostring(item.Name), quality = item.Quality,
        band = band, leaves = {}, subs = {}, total = 0, key = idOf(item), sellSelf = selfReason == nil and 1 or 0 }
    if selfReason ~= nil then addBad(node, selfReason, 1) end
    node.lname = lower(node.name)
    local groups = {}
    local subs = {}
    local kids = {}
    for child in each(item.ContainedItems) do kids[#kids + 1] = child end
    for _, child in ipairs(kids) do
        if not child.Removed and isVisibleContent(child) then addChild(node, groups, subs, child, depth) end
    end
    local extra = itemBoxExtra(item)
    if extra ~= nil then
        -- обычно в слоте лежит хотя бы один такой же предмет: добавляем запас к его строке
        local physical = groups[leafKey(extra.ident, extra.quality, extra.cond)]
        local prefab = physical and physical.prefab or safe(function() return ItemPrefab.Find(nil, extra.ident) end)
        if prefab ~= nil then
            -- виртуальный запас ящика: продаётся так же, как предмет из слота
            local reason = nil
            if not safe(function() return prefab.CanBeSold end, false) then
                reason = "нет цены"
            elseif extra.cond ~= nil and extra.cond < 90 and not safe(function() return prefab.AllowSellingWhenBroken end, false) then
                reason = "сломано"
            end
            addLeaf(node, groups, prefab, physical and physical.name or tostring(prefab.Name), extra.quality, extra.count, extra.cond, reason)
        end
    end
    node.subs = mergeNodes(subs)
    for _, s in ipairs(node.subs) do node.total = node.total + s.count + s.total end
    table.sort(node.leaves, function(a, b)
        if a.name ~= b.name then return a.name < b.name end
        if a.quality ~= b.quality then return a.quality > b.quality end
        return a.band > b.band
    end)
    return node
end

-- Одинаковые вложенные контейнеры (6 сварочных аппаратов с баками) сливаются в одну строку.
function mergeNodes(list)
    local byKey, out = {}, {}
    for _, n in ipairs(list) do
        local key = n.key .. "#" .. n.quality .. "#" .. (n.band or 100) .. (groupItems and "" or ("@" .. n.item.ID))
        local m = byKey[key]
        if m == nil then
            m = { item = n.item, items = {}, count = 0, name = n.name, lname = n.lname, quality = n.quality, band = n.band or 100,
                leaves = {}, subs = {}, total = 0, key = n.key, merged = {}, mergedSubs = {}, sellSelf = 0 }
            byKey[key] = m
            table.insert(out, m)
        end
        m.count = m.count + 1
        m.sellSelf = m.sellSelf + (n.sellSelf or 0)
        mergeBad(m, n)
        for _, it in ipairs(n.items) do table.insert(m.items, it) end
        for _, g in ipairs(n.leaves) do
            local mg = m.merged[g.gkey or g.key]
            if mg == nil then
                mg = { key = g.key, name = g.name, lname = g.lname, prefab = g.prefab, quality = g.quality, band = g.band,
                    count = 0, cond = 0, condN = 0, condMin = 101, sellable = 0 }
                mg.gkey = g.gkey
                m.merged[g.gkey or g.key] = mg
                table.insert(m.leaves, mg)
            end
            mg.count = mg.count + g.count
            if g.items ~= nil then
                mg.items = mg.items or {}
                for _, x in ipairs(g.items) do table.insert(mg.items, x) end
            end
            mg.sellable = mg.sellable + (g.sellable or 0)
            mergeBad(mg, g)
            mg.cond = mg.cond + g.cond
            mg.condN = mg.condN + g.condN
            if g.condMin < mg.condMin then mg.condMin = g.condMin end
            m.total = m.total + g.count
        end
        for _, s in ipairs(n.subs) do table.insert(m.mergedSubs, s) end
    end
    for _, m in ipairs(out) do
        m.subs = mergeNodes(m.mergedSubs)
        for _, s in ipairs(m.subs) do m.total = m.total + s.count + s.total end
        m.merged, m.mergedSubs = nil, nil
        table.sort(m.leaves, function(a, b)
            if a.name ~= b.name then return a.name < b.name end
            if a.quality ~= b.quality then return a.quality > b.quality end
            return a.band > b.band
        end)
    end
    table.sort(out, function(a, b)
        if a.name ~= b.name then return a.name < b.name end
        if a.quality ~= b.quality then return a.quality > b.quality end
        return a.band > b.band
    end)
    return out
end

-- «На полу» одного отсека: псевдохранилище из предметов, лежащих без инвентаря.
local function buildFloorNode(items)
    local node = { item = items[1], items = {}, count = 0, name = "На полу", quality = 0, band = 100,
        leaves = {}, subs = {}, total = 0, key = "floor", sellSelf = 0, floor = true }
    node.lname = lower(node.name)
    local groups, subs = {}, {}
    for _, it in ipairs(items) do
        if not it.Removed then addChild(node, groups, subs, it, 1) end
    end
    node.subs = mergeNodes(subs)
    for _, sn in ipairs(node.subs) do node.total = node.total + sn.count + sn.total end
    table.sort(node.leaves, function(a, b)
        if a.name ~= b.name then return a.name < b.name end
        if a.quality ~= b.quality then return a.quality > b.quality end
        return a.band > b.band
    end)
    return node
end

-- плоский счёт по типам для «Сводки»: листья и сами вложенные контейнеры
local function flatten(node, flat)
    for _, g in ipairs(node.leaves) do
        local f = flat[g.key]
        if f == nil then
            f = { name = g.name, prefab = g.prefab, quality = g.quality, band = g.band, count = 0, sellable = 0 }
            flat[g.key] = f
        end
        f.count = f.count + g.count
        f.sellable = f.sellable + (g.sellable or 0)
        mergeBad(f, g)
    end
    for _, s in ipairs(node.subs) do
        local key = s.key .. "#" .. s.quality .. "#" .. (s.band or 100)
        local f = flat[key]
        if f == nil then
            f = { name = s.name, prefab = s.item.Prefab, quality = s.quality, band = s.band or 100, count = 0, sellable = 0 }
            flat[key] = f
        end
        f.count = f.count + s.count
        f.sellable = f.sellable + (s.sellSelf or 0)
        mergeBad(f, s)
        flatten(s, flat)
    end
    return flat
end

---------------------------------------------------------------- поэтапное сканирование
-- Раньше всё собиралось за один кадр раз в секунду: тысячи обращений к игре, рывок.
-- Теперь работа размазана по кадрам:
--   фаза "items": обход Item.ItemList по ST.ITEM_BUDGET предметов за кадр, раз в ST.ITEM_RESCAN сек -
--                 ищем кандидатов (хранилища и таблички текущей лодки);
--   фаза "nodes": сборка деревьев содержимого по ST.NODE_BUDGET хранилищ за кадр, раз в ST.NODE_RESCAN сек.
-- Между сканами список обновляется из кэша: дёшево пересчитываются только расстояния.

local cache = {
    sub = nil,            -- лодка, для которой собран кэш
    cands = {},           -- { item, machine } найденные хранилища
    floor = {},           -- предметы, лежащие на полу
    markerItems = {},     -- найденные таблички
    containers = {},      -- готовые данные: { item, machine, name, hull, node, flat, zone }
    version = 0,          -- растёт после каждой завершённой сборки
    lastItemScan = -100,
    lastNodeScan = -100,
}
local scan = nil

-- Доступ к List<Item> по индексу переживает изменение списка между кадрами (перечислитель бы упал).
-- Как MoonSharp отдаёт индексатор - заранее неизвестно (а list[i] может молча вернуть nil),
-- поэтому способ определяется пробой; если ни один не работает - список копируется в Lua-таблицу.
local accessMode = nil   -- "idx0" | "idx1" | "get" | "copy"

-- Песочница LuaCs не регистрирует List<Item> сама: без этого у Item.ItemList нет Count и индекса.
-- Регистрация System.Collections.* в песочнице разрешена.
for _, name in ipairs({
    "System.Collections.Generic.List`1[Barotrauma.Item]",
    "System.Collections.Generic.List`1[[Barotrauma.Item]]",
}) do
    if pcall(function() LuaUserData.RegisterType(name) end) then break end
end

local function probeAccess(list, n)
    if n == 0 then return "copy" end
    local function try(f)
        local ok, v = pcall(f)
        return ok and v ~= nil
    end
    if try(function() return list[0] end) then return "idx0" end
    if try(function() return list.get_Item(0) end) then return "get" end
    if try(function() return list[1] end) and not try(function() return list[n + 1] end) then return "idx1" end
    return "copy"
end

local function itemAt(s, i)
    local mode = s.mode
    if mode == "idx0" then return s.list[i] end
    if mode == "get" then return s.list.get_Item(i) end
    if mode == "idx1" then return s.list[i + 1] end
    return s.copy[i + 1]
end

local function startScan(full)
    local sub = currentSub()
    if sub == nil then return end
    if cache.sub == nil or cache.sub.ID ~= sub.ID then
        full = true
        cache.sub = sub
        cache.containers = {}
    end
    local list = Item.ItemList
    -- Count есть, только если тип List<Item> зарегистрирован в LuaCs (см. регистрацию выше)
    local n = safe(function() return tonumber(list.Count) end)
    scan = {
        phase = full and "items" or "nodes", sub = sub, list = list, n = n or 0, i = 0,
        cands = full and {} or cache.cands, markerItems = full and {} or cache.markerItems,
        floor = full and {} or cache.floor,
        seen = {}, j = 1, out = {},
    }
    -- Изменённые хранилища помечает перехват Inventory.PutItem/RemoveItem (cache.dirty, ниже по файлу).
    -- Остальные берём из прошлой сборки; раз в ST.FULL_NODES - всё заново (прочность, заряд и т.п.
    -- меняются без перекладывания). Новая волна пометок копится уже в новом cache.dirty.
    local now = Timer.GetTime()
    scan.reuse = not full and cache.byId ~= nil and cache.hookOk == true
        and now - (cache.lastFullNodes or -1000) < ST.FULL_NODES
    scan.dirty = cache.dirty or {}
    cache.dirty = {}
    if not scan.reuse then cache.lastFullNodes = now end
    if full then
        local mode = (n ~= nil) and probeAccess(list, n) or "copy"
        scan.mode = mode
        if mode == "copy" then
            -- запасной путь: одна быстрая копия ссылок, дальше обработка всё равно по кусочкам
            local copy = {}
            if type(list) == "table" then
                for _, item in pairs(list) do copy[#copy + 1] = item end
            else
                for item in list do copy[#copy + 1] = item end
            end
            scan.copy = copy
            scan.n = #copy
        end
        if mode ~= accessMode then
            print("[StorageTerminal] доступ к списку предметов: " .. mode .. ", предметов " .. tostring(scan.n))
            accessMode = mode
        end
    end
    local now = Timer.GetTime()
    cache.lastNodeScan = now
    if full then cache.lastItemScan = now end
end

local function isFloorItem(item)
    if item.NonInteractable or item.IsHidden then return false end
    if not isPickable(item) then return false end
    return safe(function() return item.body ~= nil and item.body.Enabled end, false) == true
end

local function considerItem(s, item)
    if item == nil or item.Removed or s.seen[item.ID] then return end
    s.seen[item.ID] = true
    local isub = item.Submarine
    if isub == nil or isub.ID ~= s.sub.ID or item.ParentInventory ~= nil then return end
    if idOf(item) == ST.MARKER then
        table.insert(s.markerItems, item)
    elseif isFloorItem(item) then
        -- лежит на полу: подбираемый, без инвентаря-родителя, с включённым телом
        -- (у прикрученного к стене и подключённых проводов тело выключено)
        table.insert(s.floor, item)
    elseif item.OwnInventory ~= nil and isAccessibleContainer(item) then
        table.insert(s.cands, { item = item, machine = isMachine(item) })
    end
end

local function computeZones(containers, markerItems)
    local markers = {}
    for _, m in ipairs(markerItems) do
        if not m.Removed then
            table.insert(markers, { item = m, pos = m.WorldPosition, hull = m.CurrentHull, text = labelText(m) })
        end
    end
    for _, c in ipairs(containers) do
        local best, bestD = nil, math.huge
        local cpos = c.item.WorldPosition
        for _, m in ipairs(markers) do
            local d = dist(cpos, m.pos)
            local sameHull = c.hull ~= nil and m.hull ~= nil and m.hull.ID == c.hull.ID
            local score = sameHull and (d - 1e6) or d
            if (sameHull or d <= ST.ZONE_RADIUS) and score < bestD then
                best, bestD = m, score
            end
        end
        c.zone = best and best.text or ""
    end
end

-- Источники (Settings объявлен ниже - держим отдельные переменные): хранилища и пол лодки, инвентари ботов
local SRC = { sub = true, bots = false }
pcall(function() LuaUserData.RegisterType("System.Collections.Generic.List`1[Barotrauma.Character]") end)

-- свои боты для «Инвентари ботов»: люди своей команды под ИИ, живые, не тот, за кого играешь
local function scanCrewBots()
    local me = Character.Controlled
    local out = {}
    for ch in each(Character.CharacterList) do
        local ok = safe(function()
            return not ch.IsDead and not ch.Removed and ch.IsHuman and ch.AIController ~= nil
                and (me == nil or (ch.ID ~= me.ID and ch.TeamID == me.TeamID))
        end, false)
        if ok then out[#out + 1] = ch end
    end
    return out
end

-- Бот - не предмет, а терминал везде ждёт предмет-хранилище: «представитель» отдаёт то, что
-- читают список, подсветка и линия (позиция, рамка, отсек, лодка), из самого бота.
local function botProxy(ch, prefab)
    local px = { isProxy = true, char = ch, ID = 900000000 + ch.ID, Name = ch.Name }
    return setmetatable(px, { __index = function(_, k)
        if k == "Removed" then return ch.Removed or ch.IsDead
        elseif k == "WorldPosition" then return ch.WorldPosition
        elseif k == "WorldRect" then
            local w = ch.WorldPosition
            return { X = w.X - 40, Y = w.Y + 90, Width = 80, Height = 180 }
        elseif k == "Submarine" then return ch.Submarine
        elseif k == "CurrentHull" then return ch.CurrentHull
        elseif k == "Prefab" then return prefab
        end
        return nil
    end })
end

local function stepScan()
    local s = scan
    if s.phase == "items" then
        -- список мог укоротиться между кадрами: не выходим за текущий размер
        if s.mode ~= "copy" then s.n = math.min(s.n, safe(function() return tonumber(s.list.Count) end) or s.n) end
        local last = math.min(s.i + ST.ITEM_BUDGET, s.n)
        for i = s.i, last - 1 do
            local ok, item = pcall(itemAt, s, i)
            if ok then considerItem(s, item) end
        end
        s.i = last
        if s.i >= s.n then
            s.phase = "nodes"
            if s.mode ~= nil then
                local msg = string.format("[StorageTerminal] найдено хранилищ: %d, табличек: %d", #s.cands, #s.markerItems)
                if msg ~= cache.lastFoundMsg then print(msg) cache.lastFoundMsg = msg end
            end
        end
        return
    end

    -- фаза "nodes"
    local function buildOne(c)
        local prev = s.reuse and not s.dirty[c.item.ID] and cache.byId[c.item.ID] or nil
        if prev ~= nil and not c.item.Removed then
            table.insert(s.out, prev)      -- не менялось: из прошлой сборки
            return
        end
        if not c.item.Removed then
            local node = buildNode(c.item, 1)
            local hull = c.item.CurrentHull
            table.insert(s.out, {
                item = c.item, machine = c.machine, name = node.name, hull = hull, where = hullName(hull),
                tint = c.item.SpriteColor, node = node, flat = flatten(node, {}), zone = "",
            })
        end
    end
    if ST.SLICE.ok then
        -- по времени: сопрограмма собирает хранилища подряд и прерывается, когда кадр исчерпан
        if s.co == nil then
            s.co = coroutine.create(function()
                for j = 1, #s.cands do buildOne(s.cands[j]) end
            end)
        end
        ST.SLICE.on, ST.SLICE.deadline = true, os.clock() * 1000 + ST.SLICE_MS
        local okCo, errCo = coroutine.resume(s.co)
        ST.SLICE.on = false
        if not okCo then
            -- сопрограммы не работают в этой песочнице: дальше по-старому, по 4 хранилища
            print("[StorageTerminal] сборка по времени недоступна, по-старому: " .. tostring(errCo))
            ST.SLICE.ok = false
            s.co, s.out, s.j = nil, {}, 1
            return
        end
        s.j = (coroutine.status(s.co) == "dead") and (#s.cands + 1) or s.j
    else
        local last = math.min(s.j + ST.NODE_BUDGET - 1, #s.cands)
        for j = s.j, last do buildOne(s.cands[j]) end
        s.j = last + 1
    end
    if s.j > #s.cands then
        -- дальше «На полу» и боты - тоже порциями по кадрам (раньше всё разом: рывок раз в 2 с)
        local byHull, order = {}, {}
        for _, it in ipairs(s.floor) do
            if not it.Removed and it.ParentInventory == nil then
                local h = it.CurrentHull
                local hk = h and h.ID or -1
                if byHull[hk] == nil then
                    byHull[hk] = { hull = h, items = {} }
                    order[#order + 1] = byHull[hk]
                end
                table.insert(byHull[hk].items, it)
            end
        end
        s.floorGroups, s.fi = order, 1
        s.bots, s.bi = SRC.bots and scanCrewBots() or {}, 1   -- инвентари ботов - только если источник включён
        s.phase = "floor"
    end
end

-- «На полу»: отсек за кадр; инвентари ботов: по два за кадр; затем сборка готова
local function stepScanTail()
    local s = scan
    if s.phase == "floor" then
        local g = s.floorGroups[s.fi]
        if g ~= nil then
            local node = buildFloorNode(g.items)
            if node.total > 0 then
                table.insert(s.out, {
                    item = g.items[1], floor = true, floorItems = g.items, machine = false, name = "На полу", hull = g.hull,
                    where = g.hull and hullName(g.hull) or "снаружи", tint = nil, node = node, flat = flatten(node, {}), zone = "",
                })
            end
            s.fi = s.fi + 1
            return
        end
        s.phase = "bots"
        return
    end
    if s.phase == "bots" then
        for _ = 1, 2 do
            local ch = s.bots[s.bi]
            if ch == nil then break end
            s.bi = s.bi + 1
            local items = {}
            pcall(function() for it in ch.Inventory.AllItems do items[#items + 1] = it end end)
            if #items > 0 then
                local node = buildFloorNode(items)
                node.name, node.lname, node.key = "Бот · " .. tostring(ch.Name), lower("Бот · " .. tostring(ch.Name)), "bot"
                if node.total > 0 then
                    local hull = ch.CurrentHull
                    table.insert(s.out, {
                        item = botProxy(ch, items[1].Prefab), bot = true, machine = false, name = node.name, hull = hull,
                        where = hull and hullName(hull) or "снаружи", tint = nil, node = node, flat = flatten(node, {}), zone = "",
                    })
                end
            end
        end
        if s.bi <= #s.bots then return end
        computeZones(s.out, s.markerItems)
        cache.cands, cache.markerItems, cache.containers, cache.floor = s.cands, s.markerItems, s.out, s.floor
        cache.byId = {}
        for _, e in ipairs(s.out) do
            if not e.floor and not e.bot then cache.byId[e.item.ID] = e end
        end
        cache.version = cache.version + 1
        scan = nil
    end
end

-- Видимый набор из кэша: фильтры, свежие расстояния, сортировка.
-- Замер: шаги дольше 8 мс - в perf.log (настоящие часы: os.clock, иначе Stopwatch .NET)
ST.PERF = { lines = {}, file = MOD_PATH and (tostring(MOD_PATH) .. "/perf.log") or nil }
do
    local P = ST.PERF
    local okc = pcall(function() return os.clock() end)
    local sw = nil
    if not okc then
        pcall(function()
            local SW = LuaUserData.CreateStatic("System.Diagnostics.Stopwatch")
            sw = SW.StartNew()
        end)
    end
    function P.now()
        if okc then return os.clock() * 1000 end
        if sw ~= nil then return sw.Elapsed.TotalMilliseconds end
        return nil
    end
    function P.note(what, t0)
        if t0 == nil then return end
        local ms = P.now() - t0
        if ms < 8 then return end
        P.lines[#P.lines + 1] = string.format("%.1f  %-14s %6.1f мс", Timer.GetTime(), what, ms)
        if #P.lines > 200 then table.remove(P.lines, 1) end
        if P.file then pcall(function() File.Write(P.file, table.concat(P.lines, "\n") .. "\n") end) end
    end
    P.lines[1] = "часы: " .. (okc and "os.clock" or (sw and "Stopwatch" or "нет"))
end

local function collect(showMachines, showEmpty)
    local me = Character.Controlled
    local origin = me and me.WorldPosition
    local containers, markers = {}, {}
    if origin == nil then return containers, markers end
    for _, c in ipairs(cache.containers) do
        local srcOk = (c.bot and SRC.bots) or (not c.bot and SRC.sub)
        if srcOk and not c.item.Removed and (showMachines or not c.machine) and (c.node.total > 0 or showEmpty) then
            c.d = dist(origin, c.item.WorldPosition)
            table.insert(containers, c)
        end
    end
    for _, m in ipairs(cache.markerItems) do
        if not m.Removed then
            table.insert(markers, { item = m, text = labelText(m), hull = m.CurrentHull, d = dist(origin, m.WorldPosition) })
        end
    end
    table.sort(containers, function(a, b) return a.d < b.d end)
    table.sort(markers, function(a, b) return a.d < b.d end)
    return containers, markers
end

-- Оставляет в дереве только совпадения с запросом. Узел, совпавший по имени, остаётся целиком.
local function filterNode(node, q)
    if q == "" or node.lname:find(q, 1, true) then return node, node.total end
    local out = { item = node.item, items = node.items, count = node.count, name = node.name, lname = node.lname,
        quality = node.quality, key = node.key, leaves = {}, subs = {}, total = 0 }
    for _, g in ipairs(node.leaves) do
        if g.lname:find(q, 1, true) then
            table.insert(out.leaves, g)
            out.total = out.total + g.count
        end
    end
    for _, s in ipairs(node.subs) do
        local f, n = filterNode(s, q)
        if f ~= nil then
            table.insert(out.subs, f)
            out.total = out.total + n
        end
    end
    if #out.leaves == 0 and #out.subs == 0 then return nil, 0 end
    return out, out.total
end

---------------------------------------------------------------- состояние интерфейса

local ui = {
    mode = nil, held = nil, minimap = nil,
    tab = "store", query = "", showMachines = false, showEmpty = false, liveSort = true,
    expanded = {}, lastRefresh = -100, selectedMarker = nil,
    target = nil, lookup = {},
    pick = nil, markers = {}, lingerUntil = nil,   -- выбранный предмет, метки над шкафами, сколько держать
    listName = Lists.DEFAULT,      -- текущий список для вкладки «Списки» и Ctrl+клика
    stores = nil, storesAt = -100, -- магазины аванпоста (кэш на несколько секунд)
}

ST.STORES_REFRESH = 5

-- магазины текущего аванпоста; пересчёт не чаще раза в ST.STORES_REFRESH сек (цены кэшируются внутри)
local function getStores()
    local now = Timer.GetTime()
    if now - ui.storesAt >= ST.STORES_REFRESH then
        ui.storesAt = now
        ui.stores = currentStores()
    end
    return ui.stores
end

-- лучшая цена продажи за штуку: у торговцев аванпоста, а вне аванпоста - базовая
local function unitPrice(prefab)
    local stores = getStores()
    if stores == nil then return basePrice(prefab), nil end
    local best, bestStore = nil, nil
    for _, s in ipairs(stores) do
        local p = storePrice(s, prefab)
        if p ~= nil and (best == nil or p > best) then best, bestStore = p, s end
    end
    return best, bestStore
end

local function badText(bad)
    if bad == nil then return nil end
    local parts = {}
    for reason, n in pairs(bad) do
        if reason ~= "нет цены" then parts[#parts + 1] = reason .. ": " .. n end
    end
    if #parts == 0 then return nil end
    table.sort(parts)
    return "Не купят - " .. table.concat(parts, ", ")
end

---------------------------------------------------------------- настройки (вкладка «Настройки», файл settings.txt)

local PALETTE = {
    { name = "Бирюзовый", color = Color(110, 235, 190, 255) },
    { name = "Жёлтый", color = Color(255, 205, 95, 255) },
    { name = "Голубой", color = Color(90, 190, 255, 255) },
    { name = "Фиолетовый", color = Color(190, 130, 255, 255) },
    { name = "Красный", color = Color(255, 95, 80, 255) },
    { name = "Белый", color = Color(240, 240, 240, 255) },
}
local LINGER_CHOICES = { 0, 15, 30, 60, -1 }   -- -1: пока не снимешь выделение

local Settings = {
    color = 1,            -- индекс в PALETTE
    line = true,          -- линия от персонажа к выбранному шкафу
    markers = true,       -- метки над всеми шкафами с выбранным предметом
    slots = true,         -- подсветка ячеек в открытых инвентарях
    native = true,        -- подхватывать поиск мини-карты
    linger = 30,          -- сколько секунд держать метки после того, как убрал терминал
    sumSort = 1,          -- сортировка «Сводки»: индекс в SUM_SORTS
    ownSub = true,        -- всегда показывать свою лодку, а не ту, где стоишь
    storeBoxes = true,    -- магазин: считать «на борту» вместе с запасом ящиков Item IO
    groupRooms = true,    -- «Хранилища»: группировать по отсекам
    groupItems = true,    -- одинаковые предметы и контейнеры одной строкой
    srcSub = true,        -- источник: хранилища и пол лодки
    srcBots = false,      -- источник: инвентари ботов
    showMachines = false, -- учитывать машины (реакторы, сборщики, турели)
    showEmpty = false,    -- показывать пустые хранилища
    liveSort = true,      -- пересортировывать по расстоянию на ходу
    termX = 0,            -- смещение окна терминала после перетаскивания (пиксели экрана)
    termY = 0,
}

-- Сортировки вкладки «Сводка». Равные значения дальше упорядочиваются по названию, качеству, прочности.
local SUM_SORTS = {
    { name = "Количество",      tip = "Больше штук - выше",                          key = function(t) return -t.count end },
    { name = "Мест",            tip = "Разбросан по большему числу шкафов - выше",   key = function(t) return -t.places end },
    { name = "Стоимость",       tip = "Цена за штуку × количество, дороже - выше",   key = function(t) return -(t.value or 0) end },
    { name = "Цена за штуку",   tip = "Дороже за штуку - выше",                      key = function(t) return -(t.unit or 0) end },
    { name = "Название",        tip = "По алфавиту",                                 key = function(t) return 0 end },
    { name = "Прочность",       tip = "Самые изношенные / разряженные - выше",       key = function(t) return t.band end },
    { name = "Качество",        tip = "Лучшее качество - выше",                      key = function(t) return -t.quality end },
    { name = "Ближе",           tip = "Ближайший шкаф с предметом - выше",           key = function(t) return t.nd end },
}
local SETTINGS_FILE = MOD_PATH and (tostring(MOD_PATH) .. "/settings.txt") or nil

local function saveSettings()
    if SETTINGS_FILE == nil then return end
    local lines = {}
    for k, v in pairs(Settings) do lines[#lines + 1] = k .. "=" .. tostring(v) end
    table.sort(lines)
    pcall(function() File.Write(SETTINGS_FILE, table.concat(lines, "\n") .. "\n") end)
end

local function loadSettings()
    local ok, text = pcall(function()
        if SETTINGS_FILE ~= nil and File.Exists(SETTINGS_FILE) then return File.Read(SETTINGS_FILE) end
        return nil
    end)
    if not ok or text == nil then return end
    for k, v in tostring(text):gmatch("([%w_]+)=([^\r\n]*)") do
        local cur = Settings[k]
        if type(cur) == "boolean" then Settings[k] = (v == "true")
        elseif type(cur) == "number" then Settings[k] = tonumber(v) or cur end
    end
    if PALETTE[Settings.color] == nil then Settings.color = 1 end
    if SUM_SORTS[Settings.sumSort] == nil then Settings.sumSort = 1 end
    forceOwnSub = Settings.ownSub
    groupItems = Settings.groupItems ~= false
    SRC.sub, SRC.bots = Settings.srcSub ~= false, Settings.srcBots == true
end
loadSettings()

local function hl(alpha)
    local c = PALETTE[Settings.color].color
    if alpha == nil then return c end
    return Color(c.R, c.G, c.B, alpha)
end

-- Выбранный предмет: по нему подсвечиваются ячейки и ставятся метки над шкафами.
-- ui.pick = { ident, prefab, name }, ui.markers = { { item, count } }
local function containersWith(ident, vkey)
    local out = {}
    local prefix = ident .. "#"
    for _, c in ipairs(cache.containers) do
        if not c.item.Removed then
            local n = 0
            for key, f in pairs(c.flat) do
                if (vkey ~= nil and key == vkey) or (vkey == nil and key:sub(1, #prefix) == prefix) then n = n + f.count end
            end
            if n > 0 then out[#out + 1] = { item = c.item, count = n } end
        end
    end
    return out
end

-- vkey (необязательно) - точный вариант: тогда метки и подсветка только у предметов того же качества и прочности
local function setPick(prefab, vkey, label)
    if prefab == nil then
        ui.pick, ui.markers = nil, {}
        return
    end
    local ident = tostring(prefab.Identifier)
    ui.pick = { ident = ident, prefab = prefab, vkey = vkey, name = tostring(prefab.Name) .. (label or "") }
    ui.markers = containersWith(ident, vkey)
    ui.pickVersion = cache.version
end

---------------------------------------------------------------- нативная мини-карта

local function nativeSearch(prefab)
    local mm = ui.minimap
    if not MM_OK or mm == nil or prefab == nil then return end
    local ok, e = pcall(function()
        mm.searchBar.TextBlock.Text = prefab.Name
        mm.searchedPrefab = prefab
        mm.SearchItems(tostring(prefab.Name))
    end)
    if not ok then print("[StorageTerminal] minimap search: " .. tostring(e)) end
end

local function nativeClear()
    local mm = ui.minimap
    if not MM_OK or mm == nil then return end
    pcall(function()
        mm.searchBar.TextBlock.Text = ""
        mm.searchedPrefab = nil
        mm.MiniMapBlips = nil
    end)
end

local function clearSelection()
    ui.target = nil
    setPick(nil)
    ui.lingerUntil = nil
    nativeClear()
    for id, it in pairs(highlighted) do unhighlight(it) highlighted[id] = nil end
    ui.list.Deselect()
end

-- Та же формула, что у игры в MiniMap.SearchItems (RelativeEntityRect).
local function mapPoint(mm, target)
    local sub = ui.held and ui.held.Submarine
    if sub == nil or target.Submarine == nil or target.Submarine.ID ~= sub.ID then return nil end
    local mf, ef = mm.miniMapFrame, mm.electricalFrame
    if mf == nil or ef == nil then return nil end
    local b = sub.GetDockedBorders(false)
    if b.Width <= 0 or b.Height <= 0 then return nil end
    local bx, by = b.X + sub.WorldPosition.X, b.Y + sub.WorldPosition.Y
    local e = target.WorldRect
    local F = mf.Rect
    local z = mm.zoom or 1
    local lx = (e.X - bx) / b.Width * F.Width + e.Width / b.Width * F.Width / 2
    local ly = (by - e.Y) / b.Height * F.Height + e.Height / b.Height * F.Height / 2
    return ef.Rect.X + lx * z, ef.Rect.Y + ly * z
end

---------------------------------------------------------------- рисование

local function ring(sb, x, y, r, color, thickness)
    GUI.DrawRectangle(sb, Vector2(x - r, y - r), Vector2(r * 2, r * 2), color, false, 0, thickness)
end

local function validTarget()
    local t = ui.target
    if t == nil then return nil end
    if t.Removed then ui.target = nil return nil end
    return t
end

-- пульс на нативной мини-карте: поверх карты
local function drawMapPing(sb, comp)
    if ui.mode ~= "terminal" or not MM_OK or ui.minimap == nil then return end
    local t = validTarget()
    if t == nil then return end
    local ok, x, y = pcall(mapPoint, ui.minimap, t)
    if not ok or x == nil then return end
    local frame = ui.minimap.GuiFrame
    if frame ~= nil then
        local r = frame.Rect
        if x < r.X or x > r.X + r.Width or y < r.Y or y > r.Y + r.Height then return end
    end
    local pulse = (Timer.GetTime() * 1.6) % 1
    ring(sb, x, y, 4 + pulse * 22, hl(math.floor(255 * (1 - pulse))), 2)
    ring(sb, x, y, 3, hl(), 3)
end

-- слой мира виден, пока терминал в руке, и ещё Settings.linger секунд после (метки «догорают»)
local function overlayActive()
    if ui.mode == "terminal" then return true end
    if ui.lingerUntil == nil then return false end
    if ui.lingerUntil < 0 then return true end
    return Timer.GetTime() < ui.lingerUntil
end

local MAX_MARKERS = 16

-- метки над всеми шкафами, где лежит выбранный предмет: ромб, название, количество, расстояние
local function drawMarkers(sb, cam, me)
    if not Settings.markers or ui.pick == nil or #ui.markers == 0 then return end
    local list = {}
    for _, m in ipairs(ui.markers) do
        if not m.item.Removed then
            m.d = dist(me.WorldPosition, m.item.WorldPosition)
            list[#list + 1] = m
        end
    end
    table.sort(list, function(a, b) return a.d < b.d end)
    local now = Timer.GetTime()
    for i, m in ipairs(list) do
        if i > MAX_MARKERS then break end
        local r = m.item.WorldRect
        local top = cam.WorldToScreen(Vector2(r.X + r.Width / 2, r.Y))
        local nearest = i == 1
        local alpha = nearest and 255 or 170
        local size = nearest and (14 + 3 * math.abs(math.sin(now * 3))) or 11
        local y = top.Y - 18
        GUI.DrawRectangle(sb, Vector2(top.X, y), size, size, math.pi / 4, hl(alpha), 0, nearest and 3 or 2)
        local text = ui.pick.name .. "  ×" .. m.count .. "  ·  " .. meters(m.d)
        GUI.DrawString(sb, Vector2(top.X + size + 4, y - 9), text, hl(alpha), C.shadow, 4, GUI.Style.SmallFont)
    end
end

-- линия и рамка в мире: под всеми окнами
local function drawWorld(sb, comp)
    if not overlayActive() then return end
    local screen = GUI.Screen.Selected
    local cam = screen and screen.Cam
    local me = Character.Controlled
    if cam == nil or me == nil then return end
    pcall(drawMarkers, sb, cam, me)
    local t = validTarget()
    if t == nil then return end
    local now = Timer.GetTime()
    local r = t.WorldRect
    local tl = cam.WorldToScreen(Vector2(r.X, r.Y))
    local br = cam.WorldToScreen(Vector2(r.X + r.Width, r.Y - r.Height))
    local cx, cy = (tl.X + br.X) / 2, (tl.Y + br.Y) / 2
    if Settings.line then
        local p = cam.WorldToScreen(me.WorldPosition)
        GUI.DrawLine(sb, Vector2(p.X, p.Y), Vector2(cx, cy), hl(110), 0, 2)
    end
    local pad = 4 + 6 * math.abs(math.sin(now * 3))
    GUI.DrawRectangle(sb, Vector2(tl.X - pad, tl.Y - pad), Vector2(br.X - tl.X + pad * 2, br.Y - tl.Y + pad * 2), hl(), false, 0, 2)
    if ui.pick == nil or not Settings.markers then
        GUI.DrawString(sb, Vector2(br.X + pad + 6, tl.Y - pad), meters(dist(me.WorldPosition, t.WorldPosition)) .. "  " .. tostring(t.Name),
            hl(), C.shadow, 4, GUI.Style.SmallFont)
    end
end

---------------------------------------------------------------- A: подсветка ячеек в открытых инвентарях

-- кэш «содержит ли предмет искомое внутри» (рюкзак, ящик с инструментами...), сбрасывается при смене выбора
local containsCache, containsIdent, containsAt = {}, nil, 0

local function containsPick(item, ident)
    local now = Timer.GetTime()
    if containsIdent ~= ident or now - containsAt > 1 then
        containsCache, containsIdent, containsAt = {}, ident, now
    end
    local v = containsCache[item.ID]
    if v == nil then
        v = false
        pcall(function()
            for it in item.ContainedItemsRecursive do
                if tostring(it.Prefab.Identifier) == ident then v = true break end
            end
        end)
        containsCache[item.ID] = v
    end
    return v
end

local function onDrawSlot(instance, ptable)
    if not Settings.slots or ui.pick == nil or not overlayActive() then return end
    local item = ptable["item"]
    if item == nil then return end
    local ident = ui.pick.ident
    local direct = tostring(item.Prefab.Identifier) == ident
    if direct and ui.pick.vkey ~= nil then
        direct = safe(function() return leafKey(ident, item.Quality, itemCond(item)) end) == ui.pick.vkey
        if not direct and item.OwnInventory == nil then return end
    end
    if not direct and (item.OwnInventory == nil or not containsPick(item, ident)) then return end
    local okDraw = pcall(function()
        local sb, slot = ptable["spriteBatch"], ptable["slot"]
        local r = slot.Rect
        local off = slot.DrawOffset
        local x, y = r.X + off.X, r.Y + off.Y
        local pulse = 0.5 + 0.5 * math.sin(Timer.GetTime() * 4)
        local a = direct and math.floor(150 + 105 * pulse) or 120
        GUI.DrawRectangle(sb, Vector2(x - 2, y - 2), Vector2(r.Width + 4, r.Height + 4), hl(a), false, 0, direct and 4 or 2)
        if direct then
            GUI.DrawRectangle(sb, Vector2(x, y), Vector2(r.Width, r.Height), hl(math.floor(35 * pulse)), true, 0, 1)
        end
    end)
    if not okDraw then Settings.slots = false print("[StorageTerminal] подсветка ячеек отключена: ошибка отрисовки") end
end

local okSlots, errSlots = pcall(function()
    Hook.Patch("StorageTerminal.slots", "Barotrauma.Inventory", "DrawSlot", onDrawSlot, Hook.HookMethodType.After)
end)
if not okSlots then print("[StorageTerminal] подсветка ячеек недоступна: " .. tostring(errSlots)) end

---------------------------------------------------------------- C: связка с поиском мини-карты

-- поиск в строке мини-карты (любого монитора/планшета) выбирает предмет и для терминала
local function onNativeSearch(instance, ptable)
    if not Settings.native or not MM_OK then return end
    local prefab = safe(function() return instance.searchedPrefab end)
    if prefab == nil then return end
    if ui.pick == nil or ui.pick.ident ~= tostring(prefab.Identifier) then
        setPick(prefab)
        ui.lastRefresh = -100
    end
end

local okNative, errNative = pcall(function()
    Hook.Patch("StorageTerminal.nativeHook", "Barotrauma.Items.Components.MiniMap", "SearchItems", onNativeSearch, Hook.HookMethodType.After)
end)
if not okNative then print("[StorageTerminal] связка с поиском мини-карты недоступна: " .. tostring(errNative)) end

---------------------------------------------------------------- построение окна

local function rowWidth()
    local w = ui.list.Content.Rect.Width
    if w == nil or w <= 0 then w = GUI.IntScale(420) end
    return w
end

local function noFocus(c) c.CanBeFocused = false return c end

local function textAt(parent, text, x, relW, color, align, font)
    local rt = GUI.RectTransform(Vector2(relW, 1), parent.RectTransform, GUI.Anchor.CenterLeft)
    rt.AbsoluteOffset = Point(x, 0)
    local tb = GUI.TextBlock(rt, text, color, font, align or GUI.Alignment.CenterLeft)
    tb.OverflowClip = true
    return noFocus(tb)
end

local function textRight(parent, text, relW, color, font)
    local rt = GUI.RectTransform(Vector2(relW, 1), parent.RectTransform, GUI.Anchor.CenterRight)
    rt.AbsoluteOffset = Point(GUI.IntScale(6), 0)
    local tb = GUI.TextBlock(rt, text, color, font, GUI.Alignment.CenterRight)
    return noFocus(tb)
end

local function iconAt(parent, prefab, x, size, tint)
    if prefab == nil then return end
    local sprite, color = iconOf(prefab)
    if sprite == nil then return end
    local rt = GUI.RectTransform(Point(size, size), parent.RectTransform, GUI.Anchor.CenterLeft)
    rt.AbsoluteOffset = Point(x, 0)
    local img = GUI.Image(rt, sprite, true)
    if tint ~= nil then img.Color = tint elseif color ~= nil then img.Color = color end
    noFocus(img)
end

-- полоска прочности под иконкой
local function durabilityBar(parent, x, size, h, pct)
    local rt = GUI.RectTransform(Point(size, GUI.IntScale(3)), parent.RectTransform, GUI.Anchor.TopLeft)
    rt.AbsoluteOffset = Point(x, h - GUI.IntScale(4))
    local bar = GUI.ProgressBar(rt, math.max(0, math.min(1, pct / 100)), condColor(pct))
    noFocus(bar)
end

-- Одна строка списка.
-- r: { key, kind, depth, prefab, tint, title, titleColor, tag, tagColor, right, rightColor, expandable, open, tip, cond }
local function makeRow(r)
    local h = GUI.IntScale(r.kind == "head" and 30 or 25)
    local frame = GUI.Frame(GUI.RectTransform(Point(rowWidth(), h), ui.list.Content.RectTransform), "ListBoxElement")
    frame.UserData = r.key
    if r.tip then frame.ToolTip = r.tip end
    local x = GUI.IntScale(4) + r.depth * GUI.IntScale(18)
    if r.expandable then
        textAt(frame, r.open and "-" or "+", x, 0.05, C.muted, GUI.Alignment.CenterLeft)
    end
    x = x + GUI.IntScale(14)
    local iconSize = h - GUI.IntScale(4)
    iconAt(frame, r.prefab, x, iconSize, r.tint)
    if r.cond ~= nil then durabilityBar(frame, x, iconSize, h, r.cond) end
    x = x + h + GUI.IntScale(2)
    local font = r.kind == "head" and nil or GUI.Style.SmallFont
    textAt(frame, r.title, x, r.tag and 0.46 or 0.6, r.titleColor or C.text, GUI.Alignment.CenterLeft, font)
    if r.tag then
        local tagRt = GUI.RectTransform(Vector2(0.26, 1), frame.RectTransform, GUI.Anchor.CenterRight)
        tagRt.AbsoluteOffset = Point(math.floor(rowWidth() * 0.2), 0)
        local tag = GUI.TextBlock(tagRt, r.tag, r.tagColor or C.muted, GUI.Style.SmallFont, GUI.Alignment.CenterRight)
        tag.OverflowClip = true
        noFocus(tag)
    end
    local right = textRight(frame, r.right or "", 0.2, r.rightColor or C.muted, GUI.Style.SmallFont)
    return frame, right
end

-- Раскладка окна: строки фиксированной высоты, всё оставшееся место - списку.
-- (Stretch у LayoutGroup раздаёт лишнее место всем поровну - заголовок и вкладки раздувались.)
local LAY_SPACING = 0.008

local function relayout()
    if ui.lay == nil or ui.layRows == nil or ui.list == nil then return end
    local used, n = 0, 1
    for _, r in ipairs(ui.layRows) do
        if r.comp.Visible then used, n = used + r.h, n + 1 end
    end
    local h = math.max(0.2, 1 - used - LAY_SPACING * (n - 1))
    pcall(function()
        ui.list.RectTransform.RelativeSize = Vector2(1, h)
        ui.lay.Recalculate()
    end)
end

local function showRow(row, on)
    if row == nil then return end
    on = on == true
    if row.Visible == on then return end
    row.Visible = on
    pcall(function() row.IgnoreLayoutGroups = not on end)
    relayout()
end

local function setTab(tab)
    ui.tab = tab
    for name, b in pairs(ui.tabs) do b.Selected = name == tab end
    showRow(ui.renameRow, false)
    showRow(ui.listRow, tab == "sale")
    showRow(ui.listOptRow, tab == "sale")
    showRow(ui.targetRow, false)
    ui.selEntry = nil
    showRow(ui.sortRow, tab == "sum")
    -- «Машины / Пустые / По расстоянию» нужны только хранилищам и сводке
    showRow(ui.filterRow, tab == "store" or tab == "sum")
    ui.lastSig, ui.rows = nil, nil
    ui.lastRefresh = -100
end

---------------------------------------------------------------- перенос: отметки, цель, предпросмотр
-- Shift+клик в «Хранилищах» - отметить/снять (группа, вложенный контейнер, «На полу»),
-- Alt+клик - выбрать цель (хранилище или контейнер на любой глубине).
-- Предпросмотр повторяет правила игры (ItemInventory.CanBePutInSlot): в ячейку можно, если
-- контейнер принимает предмет (CanBeContained), а в стопку - только тот же тип и качество, и все
-- целые (100%) или все пустые (0%); частично использованные не стыкуются. Размер стопки -
-- меньшее из максимума предмета и ячейки. Первый невлезший предмет - остановка.
ui.marked = {}          -- ID предмета -> { item, seq }
ui.markSeq = 0
ui.markVersion = 0
ui.dest = nil           -- { items = { контейнер, ... } } - заполняются по очереди

-- цель - контейнеры из списка (у которых есть инвентарь), без удалённых
local function destItems()
    if ui.dest == nil then return {} end
    local out = {}
    for _, it in ipairs(ui.dest.items) do
        if not it.Removed and it.OwnInventory ~= nil then out[#out + 1] = it end
    end
    if #out == 0 then ui.dest = nil end
    return out
end

local function isDestItem(it)
    if ui.dest == nil or it == nil then return false end
    for _, d in ipairs(ui.dest.items) do if d.ID == it.ID then return true end end
    return false
end

local function anyDest(items)
    for _, it in ipairs(items or {}) do if isDestItem(it) then return true end end
    return false
end

local function shiftHeld()
    return safe(function() return PlayerInput.KeyDown(Keys.LeftShift) or PlayerInput.KeyDown(Keys.RightShift) end, false)
end
local function altHeld()
    return safe(function() return PlayerInput.KeyDown(Keys.LeftAlt) or PlayerInput.KeyDown(Keys.RightAlt) end, false)
end

local function markedCount(items)
    local n = 0
    for _, it in ipairs(items or {}) do if ui.marked[it.ID] then n = n + 1 end end
    return n
end

-- отметить все; если все уже отмечены - снять
local function toggleMarks(items)
    if items == nil or #items == 0 then return end
    local all = markedCount(items) == #items
    for _, it in ipairs(items) do
        if all then
            ui.marked[it.ID] = nil
        elseif ui.marked[it.ID] == nil then
            ui.markSeq = ui.markSeq + 1
            ui.marked[it.ID] = { item = it, seq = ui.markSeq }
        end
    end
    ui.markVersion = ui.markVersion + 1
end

local function clearMarks()
    ui.marked = {}
    ui.markVersion = ui.markVersion + 1
end

-- контейнер-владелец предмета (или nil: на полу / у персонажа)
local function ownerItem(it)
    local inv = it.ParentInventory
    if inv == nil then return nil end
    local o = safe(function() return inv.Owner end)
    if o == nil or safe(function() return o.Prefab end) == nil or safe(function() return o.OwnInventory end) == nil then return nil end
    return o
end

-- «На полу · отсек > Ящик > Пояс» / «Большой шкаф > Ящик»; withSelf - добавить сам предмет в конец
local function itemPath(it, withSelf)
    local parts = {}
    if withSelf then parts[1] = tostring(it.Name) end
    local top, p, guard = it, ownerItem(it), 0
    while p ~= nil and guard < 12 do
        table.insert(parts, 1, tostring(p.Name))
        top = p
        p, guard = ownerItem(p), guard + 1
    end
    if top.ParentInventory == nil and safe(function() return top.body ~= nil and top.body.Enabled end) then
        table.insert(parts, 1, "На полу · " .. hullName(top.CurrentHull))
    end
    if #parts == 0 then return "?" end
    return table.concat(parts, " > ")   -- стрелки «→» в шрифте игры нет
end

-- предмет лежит внутри другого (или это он сам)
local function isInside(it, container)
    local p, guard = it, 0
    while p ~= nil and guard < 16 do
        if p.ID == container.ID then return true end
        p, guard = ownerItem(p), guard + 1
    end
    return false
end

local function condClass(it)
    if safe(function() return it.IsFullCondition end) then return "full" end
    if math.abs(safe(function() return it.Condition end, 1) or 1) < 0.001 then return "zero" end
    return "part"
end

local function slotOf(inv, i)
    local n, first = 0, nil
    pcall(function()
        for x in inv.GetItemsAt(i) do
            n = n + 1
            if first == nil then first = x end
        end
    end)
    if first == nil then return nil end
    return { ident = idOf(first), quality = first.Quality, cls = condClass(first), count = n, name = tostring(first.Name) }
end

local function canContain(cont, it, i)
    local ok, r = pcall(function() return cont.CanBeContained(it, i) end)
    if not ok then return true end
    return r == true
end

local function maxStack(inv, cont, it, i)
    local a = safe(function() return it.Prefab.GetMaxStackSize(inv) end, 1) or 1
    local b = safe(function() return cont.GetMaxStackSize(i) end, a) or a
    return math.min(a, b)
end

-- раскладка отмеченных предметов в цель; возвращает результаты по порядку и сводку
local function simulateTransfer()
    local list = {}
    for id, m in pairs(ui.marked) do
        if m.item.Removed then ui.marked[id] = nil else list[#list + 1] = m end
    end
    table.sort(list, function(a, b) return a.seq < b.seq end)
    local res = { items = {}, ok = 0, nofit = 0, skipped = 0, stopped = 0, limited = 0 }
    local preset = ui.preset
    local limit = (preset and preset.limit or 0) or 0
    local dests = {}
    if preset ~= nil and preset.to == "itembox" then dests = ui.PR.boxDests() end
    for _, d in ipairs((preset ~= nil and preset.to == "itembox") and {} or destItems()) do
        local inv = d.OwnInventory
        local cont = safe(function() return inv.Container end)
        if cont ~= nil then
            local e = { item = d, inv = inv, cont = cont, cap = tonumber(safe(function() return inv.Capacity end)) or 0, slots = {} }
            for i = 0, e.cap - 1 do e.slots[i] = slotOf(inv, i) end
            dests[#dests + 1] = e
        end
    end
    local function tryPlace(e, it, cls, id, q)
        if e.box then
            -- ящик Item IO: свой тип, качество и класс прочности (целые/пустые), пока есть место в запасе
            if e.ident == id and e.quality == q and cls == (e.cls or "full") and cls ~= "part" and e.room > 0 then
                e.room = e.room - 1
                return e.slot
            end
            return nil
        end
        for i = 0, e.cap - 1 do      -- сначала в стопку к таким же
            local sl = e.slots[i]
            if sl ~= nil and sl.ident == id and sl.quality == q and sl.cls == cls and cls ~= "part"
                and sl.count < maxStack(e.inv, e.cont, it, i) and canContain(e.cont, it, i) then
                sl.count = sl.count + 1
                return i
            end
        end
        for i = 0, e.cap - 1 do      -- потом в первую пустую ячейку
            if e.slots[i] == nil and canContain(e.cont, it, i) then
                e.slots[i] = { ident = id, quality = q, cls = cls, count = 1, name = tostring(it.Name) }
                return i
            end
        end
        return nil
    end
    local stopped = false
    for _, m in ipairs(list) do
        local it = m.item
        local r = { item = it }
        local owner = ownerItem(it)
        local selfHit = false
        for _, e in ipairs(dests) do if isInside(e.item, it) then selfHit = true end end
        if #dests == 0 then
            r.status = "nodest"
        elseif limit > 0 and res.ok >= limit then
            r.status = "limit"; res.limited = res.limited + 1
        elseif stopped then
            r.status = "stopped"; res.stopped = res.stopped + 1
        elseif selfHit then
            r.status = "self"; res.skipped = res.skipped + 1
        elseif owner ~= nil and isDestItem(owner) then
            r.status = "already"; res.skipped = res.skipped + 1
        else
            local cls, id, q = condClass(it), idOf(it), it.Quality
            for di, e in ipairs(dests) do
                local slot = tryPlace(e, it, cls, id, q)
                if slot ~= nil then
                    r.status, r.slot, r.dest, r.destN = "ok", slot, e.item, di
                    break
                end
            end
            if r.status == "ok" then
                res.ok = res.ok + 1
            elseif preset ~= nil and preset.to == "itembox" then
                r.status = "nobox"; res.skipped = res.skipped + 1
            else
                r.status = "nofit"
                res.nofit = res.nofit + 1
                stopped = true      -- место кончилось: дальше не пытаемся
            end
        end
        res.items[#res.items + 1] = r
    end
    res.dests = #dests
    res.total = #list
    return res
end

---------------------------------------------------------------- перенос: исполнение экипажем
-- Бот по очереди: собирает отмеченные предметы себе в инвентарь (AIObjectiveGetItem, не в руки),
-- до BATCH штук или пока берёт; идёт к корневому хранилищу цели (AIObjectiveGoTo); на месте мод
-- перекладывает принесённое в запланированные ячейки (настоящая проверка игры перед каждым).
-- Нет места - стоп, остаток остаётся у бота. Задачи выдаются через SetForcedOrder, по окончании
-- или отмене - ClearForcedOrder. Работает и без терминала в руках (свой think-хук).
local JC = {
    BATCH = 8,               -- предметов за ходку
    JOB_TICK = 0.25,         -- как часто проверять задачу бота, с
    PICK_TIMEOUT = 60,       -- столько ждём, пока бот возьмёт один предмет
    GO_TIMEOUT = 120,        -- столько ждём, пока дойдёт
    DROP_RANGE = 250,        -- на таком расстоянии от хранилища уже можно раскладывать
    TAKE_RANGE = 150,        -- на таком - можно брать предмет
}

local okAI = pcall(function()
    for _, n in ipairs({ "Barotrauma.AIObjective", "Barotrauma.AIObjectiveGetItem", "Barotrauma.AIObjectiveGoTo",
        "Barotrauma.AIObjectiveManager", "Barotrauma.HumanAIController" }) do
        LuaUserData.RegisterType(n)
    end
end)
pcall(function() LuaUserData.RegisterType("System.Collections.Generic.List`1[Barotrauma.Character]") end)
local GetItemCtor = okAI and safe(function() return LuaUserData.CreateStatic("Barotrauma.AIObjectiveGetItem", true) end) or nil
local GoToCtor = okAI and safe(function() return LuaUserData.CreateStatic("Barotrauma.AIObjectiveGoTo", true) end) or nil

-- журнал в transfer.log в папке мода
local JOB_LOG = MOD_PATH and (tostring(MOD_PATH) .. "/transfer.log") or nil
local jobLogLines = {}
local function jlog(msg)
    jobLogLines[#jobLogLines + 1] = string.format("%.1f  %s", Timer.GetTime(), tostring(msg))
    if #jobLogLines > 300 then table.remove(jobLogLines, 1) end
    if JOB_LOG then pcall(function() File.Write(JOB_LOG, table.concat(jobLogLines, "\n") .. "\n") end) end
end
jlog("исполнение ботами: типы " .. (okAI and "ок" or "НЕ зарегистрированы")
    .. ", GetItem " .. tostring(GetItemCtor ~= nil) .. ", GoTo " .. tostring(GoToCtor ~= nil))

ui.job = nil            -- { bot, queue = { {item, dest, slot} }, idx, carried, phase, obj, t0, done, failed, msg }
ui.jobMsg = nil         -- итог последнего переноса
ui.moverID = nil        -- выбранный исполнитель (nil - ближайший)

-- свои боты: люди своей команды под управлением ИИ, живые, не тот, за кого играешь
local function crewBots()
    local me = Character.Controlled
    local out = {}
    for c in each(Character.CharacterList) do
        local ok = safe(function()
            return not c.IsDead and not c.Removed and c.IsHuman and c.AIController ~= nil
                and c.AIController.ObjectiveManager ~= nil
                and (me == nil or (c.ID ~= me.ID and c.TeamID == me.TeamID))
        end, false)
        if ok then out[#out + 1] = c end
    end
    table.sort(out, function(a, b) return tostring(a.Name) < tostring(b.Name) end)
    return out
end

local function pickBot(nearTo)
    local bots = crewBots()
    if ui.moverID ~= nil then
        for _, b in ipairs(bots) do if b.ID == ui.moverID then return b end end
    end
    local best, bd = nil, math.huge
    for _, b in ipairs(bots) do
        local d = nearTo and dist(b.WorldPosition, nearTo.WorldPosition) or 0
        if d < bd then best, bd = b, d end
    end
    return best
end

local function rootOf(it)
    local top, p, guard = it, ownerItem(it), 0
    while p ~= nil and guard < 16 do top, p, guard = p, ownerItem(p), guard + 1 end
    return top
end

-- лежит ли предмет у персонажа (в любом его инвентаре, в том числе в рюкзаке)
local function carriedBy(it, ch)
    local root = safe(function() return it.GetRootInventoryOwner() end)
    return root ~= nil and safe(function() return root.ID == ch.ID end, false) == true
end

-- Сколько рук нужно предмету: 0 - лезет в инвентарь (слот Any), 1 - только в руку, 2 - только двумя.
-- Важно: если предмет не лезет в инвентарь, задача «взять» берёт его в руки и при занятых руках
-- бросает на пол то, что в них (dropOtherIfCannotMove) - так можно уронить уже собранное.
pcall(function() LuaUserData.RegisterType("System.Collections.Generic.List`1[Barotrauma.InvSlotType]") end)
local handNeedCache = {}
local function handNeed(it)
    local id = idOf(it)
    local v = handNeedCache[id]
    if v ~= nil then return v end
    local any, one, two = false, false, false
    pcall(function()
        for st in it.AllowedSlots do
            local t = tostring(st)
            if t:find("Any", 1, true) then any = true
            elseif t:find("RightHand", 1, true) and t:find("LeftHand", 1, true) then two = true
            elseif t:find("Hand", 1, true) then one = true end
        end
    end)
    v = any and 0 or (one and 1 or (two and 2 or 1))
    handNeedCache[id] = v
    return v
end

-- руки, занятые уже собранным
local function handsUsed(job)
    local used = 0
    for _, c in ipairs(job.carried) do used = used + handNeed(c.item) end
    return used
end

pcall(function()
    LuaUserData.RegisterType("System.Collections.Generic.List`1[Barotrauma.Hull]")
    LuaUserData.RegisterType("System.Collections.Generic.List`1[Barotrauma.FireSource]")
end)

-- Причина не переносить (nil - спокойно): пожар, вода > 30% в отсеке, чужие/монстры на борту.
-- «Надёжнее не запустить, чем сломаться посередине».
function ui.dangerReason()
    local sub = Submarine.MainSub
    if sub == nil then return nil end
    local me = Character.Controlled
    local reason = nil
    pcall(function()
        for h in sub.GetHulls(false) do
            local fires = safe(function() return h.FireSources.Count end, 0) or 0
            if fires > 0 then reason = "пожар: " .. hullName(h) return end
            local water = safe(function() return h.WaterPercentage end, 0) or 0
            if water > 30 then reason = "затоплен отсек " .. hullName(h) .. " (" .. math.floor(water) .. "%)" return end
        end
    end)
    if reason ~= nil then return reason end
    pcall(function()
        for ch in Character.CharacterList do
            local hostile = safe(function()
                return not ch.IsDead and ch.Submarine ~= nil and ch.Submarine.ID == sub.ID
                    and (me == nil or ch.TeamID ~= me.TeamID) and not ch.IsPet
            end, false)
            if hostile then reason = "на борту чужой: " .. tostring(ch.Name) return end
        end
    end)
    return reason
end

function ui.notify(text, color)
    pcall(function() GUI.AddMessage("Склад: " .. tostring(text), color or C.accent, 6) end)
end

local function stopJob(msg, failed)
    local job = ui.job
    if job ~= nil then
        pcall(function() job.bot.AIController.ObjectiveManager.ClearForcedOrder() end)
        jlog("стоп: " .. tostring(msg))
    end
    ui.job = nil
    ui.jobMsg = { text = msg, failed = failed == true }
    ui.notify(msg, failed and C.bad or C.good)
    ui.markVersion = ui.markVersion + 1
end

local function startJob()
    if not okAI or GetItemCtor == nil or GoToCtor == nil then
        ui.jobMsg = { text = "задачи ботов недоступны (см. transfer.log)", failed = true }
        return
    end
    local danger = ui.dangerReason()
    if danger ~= nil then
        ui.jobMsg = { text = "не запускаю: " .. danger, failed = true }
        ui.notify(ui.jobMsg.text, C.bad)
        return
    end
    local res = simulateTransfer()
    local queue = {}
    for _, r in ipairs(res.items) do
        if r.status == "ok" then queue[#queue + 1] = { item = r.item, dest = r.dest, slot = r.slot } end
    end
    if #queue == 0 then
        ui.jobMsg = { text = "нечего переносить: ничего не влезает", failed = true }
        return
    end
    local bot = pickBot(queue[1].item)
    if bot == nil then
        ui.jobMsg = { text = "нет свободных ботов своей команды", failed = true }
        ui.notify(ui.jobMsg.text, C.bad)
        return
    end
    -- исполнитель и цель должны быть в порядке, иначе не начинаем
    local main = Submarine.MainSub
    local why = nil
    if safe(function() return bot.IsIncapacitated end, false) then why = tostring(bot.Name) .. " без сознания"
    elseif main ~= nil and (bot.Submarine == nil or bot.Submarine.ID ~= main.ID) then why = tostring(bot.Name) .. " не на лодке" end
    for _, q in ipairs(queue) do
        local root = rootOf(q.dest)
        if why == nil and main ~= nil and (root.Submarine == nil or root.Submarine.ID ~= main.ID) then
            why = "цель не на твоей лодке: " .. tostring(root.Name)
        end
    end
    if why ~= nil then
        ui.jobMsg = { text = "не запускаю: " .. why, failed = true }
        ui.notify(ui.jobMsg.text, C.bad)
        return
    end
    ui.job = { bot = bot, queue = queue, idx = 1, carried = {}, phase = "pick", done = 0, total = #queue, t0 = Timer.GetTime() }
    ui.jobMsg = nil
    jlog("старт: " .. tostring(bot.Name) .. ", предметов " .. #queue .. (res.nofit > 0 and (", не влезет " .. (res.nofit + res.stopped)) or ""))
end

local function giveOrder(job, obj)
    pcall(function() obj.SpeakIfFails = false end)
    job.bot.AIController.ObjectiveManager.SetForcedOrder(obj)
    job.obj, job.t0 = obj, Timer.GetTime()
end

-- разложить принесённое; false - места нет (перенос останавливается)
local function dropCarried(job)
    local rest = {}
    for i, c in ipairs(job.carried) do
        local it, dest = c.item, c.dest
        if dest ~= nil and job.goTarget ~= nil and rootOf(dest).ID ~= job.goTarget.ID then
            rest[#rest + 1] = c      -- в другое хранилище: несём дальше
        elseif not it.Removed and carriedBy(it, job.bot) and dest ~= nil and not dest.Removed then
            local inv = dest.OwnInventory
            local cap = tonumber(safe(function() return inv.Capacity end)) or 0
            local put = false
            -- запланированная ячейка, иначе любая подходящая в этом же контейнере
            local order = { c.slot }
            for s = 0, cap - 1 do if s ~= c.slot then order[#order + 1] = s end end
            for _, s in ipairs(order) do
                local can = safe(function() return inv.CanBePutInSlot(it, s) end, false)
                if can then
                    put = safe(function() return inv.TryPutItem(it, s, false, true, job.bot) end, false) == true
                    if put then break end
                end
            end
            if put then
                job.done = job.done + 1
                ui.marked[it.ID] = nil
            else
                jlog("нет места для " .. tostring(it.Name) .. " в " .. tostring(dest.Name))
                return false
            end
        end
    end
    job.carried = rest
    ui.markVersion = ui.markVersion + 1
    return true
end

local function stepJob()
    local job = ui.job
    if job == nil then return end
    local bot = job.bot
    local now = Timer.GetTime()
    if bot.Removed or bot.IsDead then return stopJob("исполнитель выбыл", true) end
    if now - (job.dangerAt or 0) > 2 then
        job.dangerAt = now
        local danger = ui.dangerReason()
        if danger ~= nil then
            return stopJob("тревога, перенос остановлен (" .. danger .. "). Принесённое осталось у " .. tostring(bot.Name), true)
        end
    end
    local me = Character.Controlled
    if me ~= nil and me.ID == bot.ID then
        -- управляешь исполнителем: пауза, принесённое остаётся у него
        if not job.paused then
            job.paused = true
            pcall(function() bot.AIController.ObjectiveManager.ClearForcedOrder() end)
            jlog("пауза: управление у игрока")
            ui.notify("перенос на паузе, пока ты управляешь " .. tostring(bot.Name), C.warn)
        end
        return
    end
    if job.paused then
        job.paused = false
        jlog("продолжение")
        ui.notify("перенос продолжается: " .. tostring(bot.Name), C.warn)
        -- текущий шаг заново: задача бота была снята
        if job.phase == "going" and job.goTarget ~= nil then
            giveOrder(job, GoToCtor(job.goTarget, bot, bot.AIController.ObjectiveManager))
        else
            local q = job.queue[job.idx]
            if q ~= nil then q.viaObjective = nil end
            job.phase = "pick"
        end
        return
    end

    if job.phase == "pick" then
        if job.idx > #job.queue or #job.carried >= JC.BATCH then
            if #job.carried == 0 then return stopJob("готово: перенесено " .. job.done .. " из " .. job.total) end
            local target = rootOf(job.carried[1].dest)
            local obj = GoToCtor(target, bot, bot.AIController.ObjectiveManager)
            giveOrder(job, obj)
            job.phase, job.goTarget = "going", target
            jlog("несёт " .. #job.carried .. " шт к " .. tostring(target.Name))
            return
        end
        local q = job.queue[job.idx]
        if q.item.Removed then job.idx = job.idx + 1 return end
        if carriedBy(q.item, bot) then
            table.insert(job.carried, q)
            job.idx = job.idx + 1
            return
        end
        -- рук не хватит (заняты собранным) - сначала отнести; иначе бот уронит собранное
        local need = handNeed(q.item)
        if need == 0 and #job.carried > 0 and not safe(function() return bot.Inventory.CanBePut(q.item) end, true) then
            need = 1      -- инвентарь полон: возьмёт в руки
        end
        if need > 0 and #job.carried > 0 and handsUsed(job) + need > 2 then
            jlog("руки заняты (" .. handsUsed(job) .. "/2), несёт собранное")
            local target = rootOf(job.carried[1].dest)
            giveOrder(job, GoToCtor(target, bot, bot.AIController.ObjectiveManager))
            job.phase, job.goTarget = "going", target
            return
        end
        -- подходим к предмету (или к его хранилищу), берёт мод: TryPutItem сам учитывает слоты -
        -- свободной руки/места нет - вернёт «нельзя» и ничего не уронит (штатная задача «взять»
        -- на втором ящике в руку сдавалась, бот носил по одному)
        local at = rootOf(q.item)
        if dist(bot.WorldPosition, at.WorldPosition) < JC.TAKE_RANGE then
            job.phase = "take"
            return
        end
        giveOrder(job, GoToCtor(at, bot, bot.AIController.ObjectiveManager))
        job.phase, job.goTarget = "approach", at

    elseif job.phase == "approach" then
        local q = job.queue[job.idx]
        if dist(bot.WorldPosition, job.goTarget.WorldPosition) < JC.TAKE_RANGE or safe(function() return job.obj.IsCompleted end, false) then
            pcall(function() bot.AIController.ObjectiveManager.ClearForcedOrder() end)
            job.phase = "take"
        elseif safe(function() return job.obj.Abandon end, false) or now - job.t0 > JC.GO_TIMEOUT then
            if #job.carried > 0 then
                jlog("не дошёл до " .. tostring(q.item.Name) .. ", несёт собранное")
                local target = rootOf(job.carried[1].dest)
                giveOrder(job, GoToCtor(target, bot, bot.AIController.ObjectiveManager))
                job.phase, job.goTarget = "going", target
            else
                return stopJob("бот не может дойти до " .. tostring(q.item.Name), true)
            end
        end

    elseif job.phase == "take" then
        local q = job.queue[job.idx]
        local took = carriedBy(q.item, bot)
        if not took then
            -- два способа; ошибки - в журнал (раньше глотались, и выглядело как «руки заняты»)
            -- Список слотов (IEnumerable<InvSlotType>) из Lua в метод не проходит («doesn't match any overload»),
            -- поэтому кладём по номеру ячейки: CharacterInventory.TryPutItem(item, i, ...) сам проверяет тип
            -- ячейки (в «Any» - только то, что туда можно; в руку - если рука свободна) и ничего не роняет.
            local function bySlot()
                local inv = bot.Inventory
                local cap = tonumber(inv.Capacity) or 0
                for i = 0, cap - 1 do
                    local ok, r = pcall(function() return inv.TryPutItem(q.item, i, false, false, bot) end)
                    if ok and r == true then return true end
                end
                return false
            end
            local tries = {
                { "по ячейке", bySlot },
                { "TryPutItem", function() return bot.Inventory.TryPutItem(q.item, bot, q.item.AllowedSlots) end },
            }
            for _, t in ipairs(tries) do
                local ok, r = pcall(t[2])
                if ok and r == true then took = true break end
                if not job.takeLogged then jlog("взять " .. t[1] .. ": " .. (ok and tostring(r) or ("ОШИБКА " .. tostring(r)))) end
            end
            if not took and not job.takeLogged then
                job.takeLogged = true
                local held = {}
                pcall(function() for x in bot.HeldItems do held[#held + 1] = tostring(x.Name) end end)
                jlog("в руках у " .. tostring(bot.Name) .. ": " .. (#held > 0 and table.concat(held, ", ") or "ничего"))
            end
        end
        if took then
            table.insert(job.carried, q)
            job.idx = job.idx + 1
            job.phase = "pick"
        elseif #job.carried == 0 and not q.viaObjective then
            -- запасной путь: штатная задача «взять» (берёт по одному, но берёт)
            q.viaObjective = true
            local obj = GetItemCtor(bot, q.item, bot.AIController.ObjectiveManager, false)
            pcall(function() obj.TakeWholeStack = false end)
            giveOrder(job, obj)
            job.phase = "picking"
        elseif #job.carried > 0 then
            jlog("руки/инвентарь заняты на " .. tostring(q.item.Name) .. ", несёт " .. #job.carried .. " шт")
            local target = rootOf(job.carried[1].dest)
            giveOrder(job, GoToCtor(target, bot, bot.AIController.ObjectiveManager))
            job.phase, job.goTarget = "going", target
        else
            return stopJob("бот не может взять " .. tostring(q.item.Name) .. ": руки и инвентарь заняты", true)
        end

    elseif job.phase == "picking" then
        local q = job.queue[job.idx]
        if carriedBy(q.item, bot) then
            table.insert(job.carried, q)
            job.idx = job.idx + 1
            job.phase = "pick"
        elseif safe(function() return job.obj.Abandon end, false) or now - job.t0 > JC.PICK_TIMEOUT then
            return stopJob("бот не может взять " .. tostring(q.item.Name) .. " (см. transfer.log)", true)
        end

    elseif job.phase == "going" then
        local near = dist(bot.WorldPosition, job.goTarget.WorldPosition) < JC.DROP_RANGE
        if near or safe(function() return job.obj.IsCompleted end, false) then
            pcall(function() bot.AIController.ObjectiveManager.ClearForcedOrder() end)
            if not dropCarried(job) then return stopJob("место кончилось: перенесено " .. job.done .. " из " .. job.total, true) end
            jlog("разложил, всего " .. job.done .. "/" .. job.total)
            job.phase = "pick"
        elseif safe(function() return job.obj.Abandon end, false) or now - job.t0 > JC.GO_TIMEOUT then
            return stopJob("бот не может дойти до " .. tostring(job.goTarget.Name), true)
        end
    end
end

local jobNext = 0
Hook.Add("think", "StorageTerminal.transfer", function()
    if ui.job == nil then return end
    local now = Timer.GetTime()
    if now < jobNext then return end
    jobNext = now + JC.JOB_TICK
    local ok, err = pcall(stepJob)
    if not ok then
        jlog("ошибка: " .. tostring(err))
        stopJob("ошибка (см. transfer.log)", true)
    end
end)

ui.PR = {}
do
---------------------------------------------------------------- перенос: пресеты
-- Пресет - сохранённое правило «что -> куда -> сколько» (всё в ui.PR: в главном блоке файла
-- кончился лимит Lua на 200 локальных). Файл presets.txt в папке мода, строка на пресет:
--   name<TAB>cond<TAB>from<TAB>to<TAB>limit<TAB>types(через ,)<TAB>dest(ID через ,)
-- cond: any | used (<100%) | full (100%) | zero (0%)
-- from: sub (вся лодка) | floor (только пол) | notbox (всё, кроме лежащего в ящиках Item IO)
-- to:   dest (сохранённые контейнеры) | itembox (каждый предмет - в Item Box своего типа)
local PR = ui.PR
PR.FILE = MOD_PATH and (tostring(MOD_PATH) .. "/presets.txt") or nil
PR.list = {}
PR.COND = { any = "любая", used = "использованные", full = "целые", zero = "пустые" }
PR.COND_ORDER = { "any", "used", "full", "zero" }
PR.FROM = { sub = "вся лодка", floor = "только пол", notbox = "кроме Item Box" }
PR.FROM_ORDER = { "sub", "floor", "notbox" }
PR.TO = { dest = "сохранённая цель", itembox = "Item Box по типу" }
PR.LIMITS = { 0, 1, 2, 4, 8, 16, 32, 64 }

function PR.save()
    if PR.FILE == nil then return end
    local lines = {}
    for _, p in ipairs(PR.list) do
        local types, dest = {}, {}
        for id in pairs(p.types) do types[#types + 1] = id end
        table.sort(types)
        for _, id in ipairs(p.dest) do dest[#dest + 1] = tostring(id) end
        lines[#lines + 1] = table.concat({ p.name, p.cond, p.from, p.to, tostring(p.limit), table.concat(types, ","), table.concat(dest, ",") }, "\t")
    end
    pcall(function() File.Write(PR.FILE, table.concat(lines, "\n") .. "\n") end)
end

function PR.load()
    PR.list = {}
    local text = nil
    pcall(function() if PR.FILE and File.Exists(PR.FILE) then text = File.Read(PR.FILE) end end)
    if text == nil then
        -- первый запуск: встроенный пресет для Item IO
        PR.list = { { name = "Разложить по Item Box", cond = "any", from = "notbox", to = "itembox", limit = 0, types = {}, dest = {} } }
        PR.save()
        return
    end
    for line in tostring(text):gmatch("[^\r\n]+") do
        local f = {}
        for part in (line .. "\t"):gmatch("([^\t]*)\t") do f[#f + 1] = part end
        if #f >= 5 and f[1] ~= "" then
            local p = { name = f[1], cond = PR.COND[f[2]] and f[2] or "any", from = PR.FROM[f[3]] and f[3] or "sub",
                to = PR.TO[f[4]] and f[4] or "dest", limit = tonumber(f[5]) or 0, types = {}, dest = {} }
            for id in (f[6] or ""):gmatch("[^,]+") do p.types[id] = true end
            for id in (f[7] or ""):gmatch("[^,]+") do p.dest[#p.dest + 1] = tonumber(id) end
            PR.list[#PR.list + 1] = p
        end
    end
end
PR.load()

-- все настоящие предметы из последней сборки (без ботов): листья и вложенные контейнеры
function PR.allItems()
    local out, seen = {}, {}
    local function add(it) if it ~= nil and not seen[it.ID] then seen[it.ID] = true; out[#out + 1] = it end end
    local function walk(node)
        for _, g in ipairs(node.leaves) do for _, it in ipairs(g.items or {}) do add(it) end end
        for _, sn in ipairs(node.subs) do
            for _, it in ipairs(sn.items or {}) do add(it) end
            walk(sn)
        end
    end
    for _, c in ipairs(cache.containers) do if not c.bot then walk(c.node) end end
    return out
end

-- внутри ящика Item IO (на любой глубине)
function PR.inItemBox(it)
    local p, guard = ownerItem(it), 0
    while p ~= nil and guard < 16 do
        if isItemBox(p) then return true end
        p, guard = ownerItem(p), guard + 1
    end
    return false
end

-- ящики Item IO с местом: тип, качество, ячейка, сколько ещё влезет
-- ящики Item IO: только среди вложенных контейнеров (ящик с содержимым - всегда подузел), кэш на версию данных
function PR.boxes()
    if PR.boxCache ~= nil and PR.boxCache.version == cache.version then return PR.boxCache.list end
    local list, seen = {}, {}
    local function walk(node)
        for _, sn in ipairs(node.subs) do
            for _, it in ipairs(sn.items or {}) do
                if not seen[it.ID] and isItemBox(it) then seen[it.ID] = true; list[#list + 1] = it end
            end
            walk(sn)
        end
    end
    for _, c in ipairs(cache.containers) do if not c.bot then walk(c.node) end end
    PR.boxCache = { version = cache.version, list = list }
    return list
end

function PR.boxDests()
    local out = {}
    for _, b in ipairs(PR.boxes()) do
        if isItemBox(b) and not b.Removed then
            local cs = hasComponent(b, "ConditionStorage")
            local ident = cs and tostring(readProp(cs, "ItemIdentifier") or "") or ""
            if ident ~= "" then
                local count = tonumber(readProp(cs, "currentItemCount", "number")) or 0
                local max = tonumber(readProp(cs, "maxItemCount", "number")) or 0
                local slot = tonumber(readProp(cs, "slotIndex", "number")) or 0
                local q = tonumber(readProp(cs, "QualityStacked", "number")) or 0
                local inSlot = 0
                pcall(function() for _ in b.OwnInventory.GetItemsAt(slot) do inSlot = inSlot + 1 end end)
                local room = max - count - inSlot
                -- класс прочности стопки: по предмету в ячейке, иначе по сохранённой прочности ящика.
                -- Стопка в игре - только все целые (100%) или все пустые (0%); частично использованные не стыкуются.
                local sl = slotOf(b.OwnInventory, slot)
                local cls = sl and sl.cls or nil
                if cls == nil then
                    local cs0 = tonumber(readProp(cs, "ConditionStacked", "number"))
                    cls = (cs0 ~= nil and cs0 == cs0 and math.abs(cs0) < 0.001) and "zero" or "full"
                end
                if room > 0 and cls ~= "part" then
                    out[#out + 1] = { item = b, box = true, ident = ident, quality = q, cls = cls, slot = slot, room = room,
                        inv = b.OwnInventory, cap = 0, slots = {} }
                end
            end
        end
    end
    return out
end

function PR.condOk(p, it)
    if p.cond == "any" then return true end
    local cls = condClass(it)
    if p.cond == "used" then return cls ~= "full" end
    if p.cond == "full" then return cls == "full" end
    return cls == "zero"
end

-- найти сохранённые контейнеры по ID
function PR.resolveDest(p)
    local out = {}
    for _, id in ipairs(p.dest) do
        local e = safe(function() return Entity.FindEntityByID(id) end)
        if e ~= nil and not e.Removed and safe(function() return e.OwnInventory end) ~= nil then out[#out + 1] = e end
    end
    return out
end

-- применить: отметить подходящие предметы и выставить цель
function PR.apply(p)
    ui.preset = p
    clearMarks()
    local dl = {}
    if p.to == "dest" then
        dl = PR.resolveDest(p)
        if #dl == 0 then
            ui.dest = nil
            ui.jobMsg = { text = "пресет «" .. p.name .. "»: цель не найдена на лодке", failed = true }
            ui.notify(ui.jobMsg.text, C.bad)
            return
        end
        ui.dest = { items = dl }
    else
        ui.dest = nil
    end
    local anyType = next(p.types) == nil
    local boxTypes = nil
    if p.to == "itembox" then
        boxTypes = {}
        for _, e in ipairs(PR.boxDests()) do boxTypes[e.ident] = true end
    end
    local n = 0
    for _, it in ipairs(PR.allItems()) do
        local id = idOf(it)
        -- дешёвое сначала: тип (и есть ли ящик такого типа), пол; дорогое потом: прочность, «не в Item Box»
        local ok = not it.Removed and (anyType or p.types[id]) and (boxTypes == nil or boxTypes[id] == true)
        if ok and p.from == "floor" then ok = it.ParentInventory == nil end
        if ok and boxTypes ~= nil then ok = not isItemBox(it) end
        if ok then ok = PR.condOk(p, it) end
        if ok and p.from == "notbox" then ok = not isItemBox(it) and not PR.inItemBox(it) end
        if ok then
            for _, d in ipairs(dl) do
                if isInside(it, d) or isInside(d, it) then ok = false break end
            end
        end
        if ok then
            ui.markSeq = ui.markSeq + 1
            ui.marked[it.ID] = { item = it, seq = ui.markSeq }
            n = n + 1
        end
    end
    ui.markVersion = ui.markVersion + 1
    ui.jobMsg = { text = "пресет «" .. p.name .. "»: отмечено " .. n, failed = n == 0 }
end

-- сохранить текущие отметки и цель как пресет
function PR.fromCurrent(name)
    local p = { name = name, cond = "any", from = "sub", to = "dest", limit = 0, types = {}, dest = {} }
    local allUsed, allFull, allZero, any, allFloor = true, true, true, false, true
    for _, m in pairs(ui.marked) do
        if not m.item.Removed then
            any = true
            p.types[idOf(m.item)] = true
            local cls = condClass(m.item)
            if cls == "full" then allUsed = false else allFull = false end
            if cls ~= "zero" then allZero = false end
            if m.item.ParentInventory ~= nil then allFloor = false end
        end
    end
    -- «пустые» (0%) точнее «использованных»; всё с пола - «только пол»
    if any and allZero then p.cond = "zero" elseif any and allUsed then p.cond = "used" elseif any and allFull then p.cond = "full" end
    if any and allFloor then p.from = "floor" end
    for _, d in ipairs(destItems()) do p.dest[#p.dest + 1] = d.ID end
    if #p.dest == 0 then p.to = "itembox" end
    PR.list[#PR.list + 1] = p
    PR.save()
    return p
end

function PR.describe(p)
    local types = {}
    for id in pairs(p.types) do
        local pf = safe(function() return ItemPrefab.Find(nil, id) end)
        types[#types + 1] = pf and tostring(pf.Name) or id
    end
    table.sort(types)
    local what = (#types == 0) and "всё" or ((#types <= 2) and table.concat(types, ", ") or (types[1] .. " и ещё " .. (#types - 1)))
    return what .. " · " .. PR.COND[p.cond] .. " · " .. PR.FROM[p.from] .. " > " .. PR.TO[p.to]
        .. (p.limit > 0 and (" · до " .. p.limit .. " шт") or "")
end

local function cycle(list, cur)
    for i, v in ipairs(list) do if v == cur then return list[i % #list + 1] end end
    return list[1]
end
PR.cycle = cycle

end

local function ctrlHeld()
    return safe(function()
        return PlayerInput.KeyDown(Keys.LeftControl) or PlayerInput.KeyDown(Keys.RightControl)
    end, false)
end

-- строка «желаемое количество» под списком (видна, если у списка включены цели)
local function showTargetRow(info)
    ui.selEntry = nil
    if ui.targetRow == nil then return end
    local o = Lists.opt(ui.listName)
    if not o.targets or info == nil or info.entry == nil then
        showRow(ui.targetRow, false)
        return
    end
    ui.selEntry = { list = ui.listName, entry = info.entry, name = info.name or info.entry }
    ui.targetName.Text = info.name or info.entry
    local t = Lists.targets[ui.listName][info.entry]
    ui.syncTarget = true
    ui.targetBox.Text = t and tostring(t) or ""
    ui.syncTarget = false
    showRow(ui.targetRow, true)
end

local function onRowClicked(key)
    local info = ui.lookup[key]
    if info == nil then return end
    if ui.tab == "store" and (shiftHeld() or altHeld()) and info.kind ~= "room" then
        ui.preset = nil
        if altHeld() then
            -- цель переноса: хранилище или контейнер на любой глубине
            local cand = {}
            if info.kind == "head" and not info.floor then cand = { info.item }
            elseif info.kind == "sub" and info.node then cand = info.node.items or { info.node.item }
            elseif info.kind == "leaf" and info.group then cand = info.group.items or {} end
            local targets = {}
            for _, it in ipairs(cand) do
                if it.OwnInventory ~= nil then targets[#targets + 1] = it end
            end
            if #targets > 0 then
                if ui.dest ~= nil and isDestItem(targets[1]) then ui.dest = nil else ui.dest = { items = targets } end
                ui.markVersion = ui.markVersion + 1
            end
        else
            -- отметка: группа предметов, вложенный контейнер целиком, всё «На полу»
            if info.kind == "leaf" and info.group then toggleMarks(info.group.items)
            elseif info.kind == "sub" and info.node then toggleMarks(info.node.items)
            elseif info.kind == "head" and info.floor then toggleMarks(info.floorItems) end
        end
        ui.list.Deselect()
        ui.lastSig, ui.lastRefresh = nil, -100
        return
    end
    -- Ctrl+клик по предмету: добавить/убрать из текущего списка
    local ident = info.ident or (info.prefab and tostring(info.prefab.Identifier))
    if ctrlHeld() and ident ~= nil and info.kind ~= "head" and info.kind ~= "marker" then
        local added = Lists.toggle(ui.listName, ident, info.vkey)
        local name = (info.prefab and tostring(info.prefab.Name) or ident) .. (info.vkey and variantLabel(info.vkey) or "")
        print("[StorageTerminal] " .. name .. (added and " добавлен в " or " убран из ") .. "«" .. ui.listName .. "»")
        ui.list.Deselect()
        ui.lastRefresh = -100
        return
    end
    if info.kind == "cfg" then
        info.apply()
        saveSettings()
        ui.lastSig, ui.lastRefresh = nil, -100
        ui.list.Deselect()
        return
    end
    if info.kind == "room" then
        ui.expanded[key] = not ui.expanded[key]
        ui.list.Deselect()
        ui.lastSig, ui.lastRefresh = nil, -100
        return
    end
    if info.kind == "head" then
        ui.expanded[key] = not ui.expanded[key]
        ui.target = info.item
        setPick(nil)
        nativeClear()
        highlight(info.item)
    elseif info.kind == "sub" then
        ui.expanded[key] = not ui.expanded[key]
        ui.target = info.top
        setPick(info.prefab, info.vkey, info.vkey and variantLabel(info.vkey) or nil)
        nativeSearch(info.prefab)
    elseif info.kind == "leaf" then
        ui.target = info.top
        setPick(info.prefab, info.vkey, info.vkey and variantLabel(info.vkey) or nil)
        nativeSearch(info.prefab)
        highlight(info.top)
    elseif info.kind == "sum" or info.kind == "sale" then
        if info.kind == "sale" then showTargetRow(info) end
        ui.target = info.nearest
        setPick(info.prefab, info.vkey, info.vkey and variantLabel(info.vkey) or nil)
        nativeSearch(info.prefab)
        if info.nearest ~= nil then highlight(info.nearest) end
        if info.prefab == nil then setPick(nil) end
    elseif info.kind == "marker" then
        ui.selectedMarker = info.item
        ui.rename.Text = labelText(info.item)
        showRow(ui.renameRow, true)
        ui.target = info.item
        highlight(info.item)
    end
    ui.lastRefresh = -100
end

local function build()
    -- слой мира: линия и рамка к цели, рисуется первым, под всеми окнами
    ui.worldRoot = GUI.Frame(GUI.RectTransform(Vector2(1, 1)), nil)
    ui.worldRoot.CanBeFocused = false
    noFocus(GUI.CustomComponent(GUI.RectTransform(Vector2(1, 1), ui.worldRoot.RectTransform), drawWorld, nil))

    ui.root = GUI.Frame(GUI.RectTransform(Vector2(1, 1)), nil)
    ui.root.CanBeFocused = false
    -- пульс на мини-карте: поверх карты, но под окном терминала
    ui.mapPing = noFocus(GUI.CustomComponent(GUI.RectTransform(Vector2(1, 1), ui.root.RectTransform), drawMapPing, nil))

    ------------------------------------------------ окно терминала
    ui.term = GUI.Frame(GUI.RectTransform(Vector2(0.3, 0.8), ui.root.RectTransform, GUI.Anchor.CenterRight), "ItemUI")
    ui.term.RectTransform.RelativeOffset = Vector2(0.008, 0)
    -- перетаскивание как у окон предметов игры: полоса сверху, тянуть за рамку и пустые места.
    -- Ручка - первая дочка окна, поэтому кнопки и список ловят мышь раньше неё.
    local okDrag, errDrag = pcall(function()
        ui.termDrag = GUI.DragHandle(GUI.RectTransform(Vector2(1, 1), ui.term.RectTransform, GUI.Anchor.Center), ui.term.RectTransform, nil)
        ui.termDrag.RectTransform.SetAsFirstChild()
        local strip = GUI.Image(GUI.RectTransform(Vector2(0.97, 0.007), ui.termDrag.RectTransform, GUI.Anchor.TopCenter), "GUIDragIndicatorHorizontal")
        strip.RectTransform.AbsoluteOffset = Point(0, GUI.IntScale(5))
        strip.CanBeFocused = false
        if Settings.termX ~= 0 or Settings.termY ~= 0 then
            ui.term.RectTransform.ScreenSpaceOffset = Point(Settings.termX, Settings.termY)
        end
    end)
    if not okDrag then print("[StorageTerminal] перетаскивание окна недоступно: " .. tostring(errDrag)) end
    local lay = GUI.LayoutGroup(GUI.RectTransform(Vector2(0.93, 0.95), ui.term.RectTransform, GUI.Anchor.Center))
    ui.lay = lay
    lay.Stretch = false
    lay.RelativeSpacing = LAY_SPACING

    local head = GUI.LayoutGroup(GUI.RectTransform(Vector2(1, 0.045), lay.RectTransform), true)
    head.Stretch = true
    ui.title = GUI.TextBlock(GUI.RectTransform(Vector2(0.52, 1), head.RectTransform), "Складской терминал", C.accent, GUI.Style.SubHeadingFont, GUI.Alignment.CenterLeft)
    ui.title.OverflowClip = true
    -- источники одним списком с галочками (мультиселект игры)
    local SOURCES = {
        { id = "srcSub", name = "Лодка", tip = "Хранилища и «На полу» своей лодки" },
        { id = "srcBots", name = "Инвентари ботов", tip = "Каждый бот своей команды - отдельное «хранилище» в отсеке, где он стоит" },
    }
    local okSrc, errSrc = pcall(function()
        local dd = GUI.DropDown(GUI.RectTransform(Vector2(0.2, 1), head.RectTransform), "", #SOURCES, "", true)
        local syncing = true
        for _, f in ipairs(SOURCES) do dd.AddItem(f.name, f.id, f.tip) end
        dd.OnSelected = function(comp, obj)
            if syncing then return true end
            local id = tostring(obj)
            local on = safe(function() return comp.RectTransform.GetChild(0).GUIComponent.Selected end)
            if on == nil then on = not Settings[id] end
            Settings[id] = on == true
            SRC.sub, SRC.bots = Settings.srcSub ~= false, Settings.srcBots == true
            saveSettings()
            ui.lastSig, ui.lastRefresh = nil, -100
            return true
        end
        for _, f in ipairs(SOURCES) do
            if (f.id == "srcSub" and SRC.sub) or (f.id == "srcBots" and SRC.bots) then dd.SelectItem(f.id) end
        end
        syncing = false
    end)
    if not okSrc then print("[StorageTerminal] список источников недоступен: " .. tostring(errSrc)) end
    local clear = GUI.Button(GUI.RectTransform(Vector2(0.28, 1), head.RectTransform), "Снять выделение", GUI.Alignment.Center, "GUIButtonSmall")
    clear.ToolTip = "Убрать линию, рамку и пульсы на карте"
    clear.OnClicked = function() clearSelection() return true end

    ui.summary = GUI.TextBlock(GUI.RectTransform(Vector2(1, 0.03), lay.RectTransform), "", C.muted, GUI.Style.SmallFont, GUI.Alignment.CenterLeft)

    local tabsRow = GUI.LayoutGroup(GUI.RectTransform(Vector2(1, 0.045), lay.RectTransform), true)
    tabsRow.Stretch = true
    tabsRow.RelativeSpacing = 0.01
    ui.tabs = {}
    local function tabButton(name, label, tip)
        local b = GUI.Button(GUI.RectTransform(Vector2(0.2, 1), tabsRow.RectTransform), label, GUI.Alignment.Center, "GUITabButton")
        b.ToolTip = tip
        b.OnClicked = function() setTab(name) return true end
        ui.tabs[name] = b
    end
    tabButton("store", "Хранилища", "Все хранилища по расстоянию, с содержимым")
    tabButton("sum", "Сводка", "Сколько всего каждого предмета и где он лежит")
    tabButton("sale", "Списки", "Свои списки: под продажу, запасы с желаемым количеством, отслеживание")
    tabButton("move", "Перенос", "Что куда поедет: отметки Shift+клик, цель Alt+клик во вкладке «Хранилища»")
    tabButton("zones", "Метки", "Таблички зон: найти и переименовать")
    tabButton("cfg", "Опции", "Цвет подсветки, линия, метки в мире, подсветка ячеек")

    -- управление списками (видно на вкладке «Списки»)
    ui.listRow = GUI.LayoutGroup(GUI.RectTransform(Vector2(1, 0.04), lay.RectTransform), true)
    ui.listRow.Stretch = true
    ui.listRow.RelativeSpacing = 0.01
    local function syncListUI()
        ui.listLabel.Text = "Список: " .. ui.listName .. "  (" .. (function()
            local i, n = 1, #Lists.order
            for k, name in ipairs(Lists.order) do if name == ui.listName then i = k end end
            return i .. "/" .. n
        end)() .. ")"
        local o = Lists.opt(ui.listName)
        ui.syncOpts = true
        for field, box in pairs(ui.optTicks or {}) do box.Selected = o[field] == true end
        ui.syncOpts = false
        showRow(ui.targetRow, false)
        ui.selEntry = nil
        ui.lastSig, ui.lastRefresh = nil, -100
    end
    ui.syncListUI = syncListUI
    local function cycleList(step)
        local idx = 1
        for i, name in ipairs(Lists.order) do if name == ui.listName then idx = i end end
        idx = ((idx - 1 + step) % #Lists.order) + 1
        ui.listName = Lists.order[idx]
        syncListUI()
    end
    local prev = GUI.Button(GUI.RectTransform(Vector2(0.08, 1), ui.listRow.RectTransform), "<", GUI.Alignment.Center, "GUIButtonSmall")
    prev.OnClicked = function() cycleList(-1) return true end
    ui.listLabel = GUI.TextBlock(GUI.RectTransform(Vector2(0.46, 1), ui.listRow.RectTransform), "Список: " .. ui.listName, C.listed, nil, GUI.Alignment.Center)
    ui.listLabel.OverflowClip = true
    local nextB = GUI.Button(GUI.RectTransform(Vector2(0.08, 1), ui.listRow.RectTransform), ">", GUI.Alignment.Center, "GUIButtonSmall")
    nextB.OnClicked = function() cycleList(1) return true end
    local newB = GUI.Button(GUI.RectTransform(Vector2(0.2, 1), ui.listRow.RectTransform), "Новый", GUI.Alignment.Center, "GUIButtonSmall")
    newB.ToolTip = "Создать список с названием из строки поиска"
    newB.OnClicked = function()
        local name = tostring(ui.search.Text or ""):gsub("^%s+", ""):gsub("%s+$", "")
        if name == "" then
            print("[StorageTerminal] впиши название нового списка в строку поиска")
            return true
        end
        Lists.ensure(name)
        listsChanged()
        ui.listName = name
        ui.search.Text = ""
        syncListUI()
        return true
    end
    local delB = GUI.Button(GUI.RectTransform(Vector2(0.18, 1), ui.listRow.RectTransform), "Удалить", GUI.Alignment.Center, "GUIButtonSmall")
    delB.ToolTip = "Удалить текущий список. Непустой - только Ctrl+клик"
    delB.OnClicked = function()
        local set = Lists.sets[ui.listName]
        if set ~= nil and next(set) ~= nil and not ctrlHeld() then
            print("[StorageTerminal] список «" .. ui.listName .. "» не пуст: удалить - Ctrl+клик по «Удалить»")
            return true
        end
        local old = ui.listName
        if Lists.delete(old) then
            print("[StorageTerminal] список «" .. old .. "» удалён")
            ui.listName = Lists.order[1]
            syncListUI()
        else
            print("[StorageTerminal] последний список удалить нельзя")
        end
        return true
    end
    showRow(ui.listRow, false)

    -- настройки текущего списка
    ui.listOptRow = GUI.LayoutGroup(GUI.RectTransform(Vector2(1, 0.035), lay.RectTransform), true)
    ui.listOptRow.Stretch = true
    ui.optTicks = {}
    local function optTick(field, label, tip, w)
        local t = GUI.TickBox(GUI.RectTransform(Vector2(w, 1), ui.listOptRow.RectTransform), label)
        t.ToolTip = tip
        t.OnSelected = function(box)
            if ui.syncOpts then return true end
            Lists.opt(ui.listName)[field] = box.Selected
            listsChanged()
            if field == "targets" and not box.Selected and ui.targetRow then showRow(ui.targetRow, false) end
            ui.lastSig, ui.lastRefresh = nil, -100
            return true
        end
        ui.optTicks[field] = t
    end
    optTick("strict", "Строго", "Вкл: Ctrl+клик добавляет только этот вариант - то же качество и та же прочность/заряд.\nВыкл: добавляется тип целиком - любые ящики, любой заряд.", 0.3)
    optTick("prices", "Цены", "Показывать цену, стоимость и у кого выгоднее продать", 0.3)
    optTick("targets", "Желаемое кол-во", "Задать каждой записи желаемое количество: видно, сколько есть и сколько не хватает, нехватка - вверху", 0.4)
    showRow(ui.listOptRow, false)

    -- сортировка (видно на вкладке «Сводка»)
    ui.sortRow = GUI.LayoutGroup(GUI.RectTransform(Vector2(1, 0.04), lay.RectTransform), true)
    ui.sortRow.Stretch = true
    ui.sortRow.RelativeSpacing = 0.01
    local function applySort(i)
        if SUM_SORTS[i] == nil or i == Settings.sumSort then return end
        Settings.sumSort = i
        saveSettings()
        if ui.sortCycle then ui.sortCycle.Text = "Сортировка: " .. SUM_SORTS[i].name end
        ui.lastSig, ui.lastRefresh = nil, -100
    end
    local sortLabel = GUI.TextBlock(GUI.RectTransform(Vector2(0.3, 1), ui.sortRow.RectTransform), "Сортировка:", C.muted, nil, GUI.Alignment.CenterRight)
    local okDrop, errDrop = pcall(function()
        local dd = GUI.DropDown(GUI.RectTransform(Vector2(0.7, 1), ui.sortRow.RectTransform), SUM_SORTS[Settings.sumSort].name, #SUM_SORTS)
        for i, srt in ipairs(SUM_SORTS) do
            local el = dd.AddItem(srt.name, i)
            pcall(function() el.ToolTip = srt.tip end)
        end
        dd.SelectItem(Settings.sumSort)
        dd.OnSelected = function(comp, obj)
            applySort(tonumber(obj) or 1)
            return true
        end
        ui.sortDrop = dd
    end)
    if not okDrop then
        -- запасной вариант: кнопка листает сортировки по кругу
        print("[StorageTerminal] выпадающий список недоступен, сортировка кнопкой: " .. tostring(errDrop))
        sortLabel.Visible = false
        ui.sortCycle = GUI.Button(GUI.RectTransform(Vector2(1, 1), ui.sortRow.RectTransform),
            "Сортировка: " .. SUM_SORTS[Settings.sumSort].name, GUI.Alignment.Center, "GUIButtonSmall")
        ui.sortCycle.ToolTip = "Клик - следующая сортировка"
        ui.sortCycle.OnClicked = function()
            applySort(Settings.sumSort % #SUM_SORTS + 1)
            return true
        end
    end
    showRow(ui.sortRow, false)

    ui.search = GUI.TextBox(GUI.RectTransform(Vector2(1, 0.045), lay.RectTransform), "")
    ui.search.ToolTip = "Поиск по предметам, хранилищам и зонам"
    ui.search.OnTextChangedDelegate = function(tb, text)
        ui.query = lower(text)
        ui.lastRefresh = -100
        return true
    end

    local row = GUI.LayoutGroup(GUI.RectTransform(Vector2(1, 0.035), lay.RectTransform), true)
    row.Stretch = true
    ui.filterRow = row
    -- фильтры одним списком с галочками (мультиселект игры); состояние - в settings.txt
    local FILTERS = {
        { id = "groupRooms", name = "По отсекам", tip = "Группировать хранилища и «На полу» по отсекам" },
        { id = "showMachines", name = "Машины", tip = "Учитывать реакторы, сборщики, турели и т.п." },
        { id = "showEmpty", name = "Пустые", tip = "Показывать пустые хранилища" },
        { id = "liveSort", name = "По расстоянию", tip = "Пересортировывать список по расстоянию, пока ходишь" },
        { id = "groupItems", name = "Группировать предметы", tip = "Одинаковые предметы и контейнеры одной строкой. Выкл - каждый отдельно, с номером ячейки" },
    }
    for _, f in ipairs(FILTERS) do ui[f.id] = Settings[f.id] == true end
    GUI.TextBlock(GUI.RectTransform(Vector2(0.18, 1), row.RectTransform), "Показать:", C.muted, nil, GUI.Alignment.CenterRight)
    local okMs, errMs = pcall(function()
        local dd = GUI.DropDown(GUI.RectTransform(Vector2(0.82, 1), row.RectTransform), "", #FILTERS, "", true)
        local syncing = true
        for _, f in ipairs(FILTERS) do dd.AddItem(f.name, f.id, f.tip) end
        dd.OnSelected = function(comp, obj)
            if syncing then return true end
            local id = tostring(obj)
            -- состояние галочки: она - единственная дочка строки списка
            local on = safe(function() return comp.RectTransform.GetChild(0).GUIComponent.Selected end)
            if on == nil then on = not ui[id] end
            ui[id] = on == true
            Settings[id] = ui[id]
            if id == "groupItems" then groupItems = ui[id]; cache.lastNodeScan = -100 end
            saveSettings()
            ui.lastSig, ui.lastRefresh = nil, -100
            return true
        end
        for _, f in ipairs(FILTERS) do
            if ui[f.id] then dd.SelectItem(f.id) end
        end
        syncing = false
        ui.filterDrop = dd
    end)
    if not okMs then
        -- запасной путь: прежние галочки
        print("[StorageTerminal] список фильтров недоступен, галочки: " .. tostring(errMs))
        for _, f in ipairs(FILTERS) do
            local t = GUI.TickBox(GUI.RectTransform(Vector2(0.2, 1), row.RectTransform), f.name)
            t.ToolTip = f.tip
            t.OnSelected = function(box)
                ui[f.id] = box.Selected
                Settings[f.id] = box.Selected
                if f.id == "groupItems" then groupItems = box.Selected; cache.lastNodeScan = -100 end
                saveSettings()
                ui.lastSig, ui.lastRefresh = nil, -100
                return true
            end
            t.Selected = ui[f.id]
        end
    end

    ui.list = GUI.ListBox(GUI.RectTransform(Vector2(1, 0.7), lay.RectTransform))
    ui.list.OnSelected = function(component, obj)
        if obj ~= nil then onRowClicked(tostring(obj)) end
        return true
    end

    ui.renameRow = GUI.LayoutGroup(GUI.RectTransform(Vector2(1, 0.045), lay.RectTransform), true)
    ui.renameRow.Stretch = true
    GUI.TextBlock(GUI.RectTransform(Vector2(0.3, 1), ui.renameRow.RectTransform), "Текст метки:", C.zone, nil, GUI.Alignment.CenterLeft)
    ui.rename = GUI.TextBox(GUI.RectTransform(Vector2(0.7, 1), ui.renameRow.RectTransform), "")
    ui.rename.OnTextChangedDelegate = function(tb, text)
        if ui.selectedMarker ~= nil then setLabelText(ui.selectedMarker, text) end
        return true
    end
    showRow(ui.renameRow, false)

    -- желаемое количество для выбранной записи списка
    ui.targetRow = GUI.LayoutGroup(GUI.RectTransform(Vector2(1, 0.045), lay.RectTransform), true)
    ui.targetRow.Stretch = true
    ui.targetRow.RelativeSpacing = 0.01
    ui.targetName = GUI.TextBlock(GUI.RectTransform(Vector2(0.34, 1), ui.targetRow.RectTransform), "", C.listed, nil, GUI.Alignment.CenterLeft)
    ui.targetName.OverflowClip = true
    local function curTarget()
        local e = ui.selEntry
        if e == nil then return 0 end
        return (Lists.targets[e.list] and Lists.targets[e.list][e.entry]) or 0
    end
    local function setTarget(n)
        local e = ui.selEntry
        if e == nil then return end
        n = math.max(0, math.floor(n or 0))
        Lists.setTarget(e.list, e.entry, n)
        ui.syncTarget = true
        ui.targetBox.Text = n > 0 and tostring(n) or ""
        ui.syncTarget = false
        ui.lastSig, ui.lastRefresh = nil, -100
    end
    local function stepOf()
        local shift = safe(function() return PlayerInput.KeyDown(Keys.LeftShift) or PlayerInput.KeyDown(Keys.RightShift) end, false)
        return shift and 10 or 1
    end
    local minus = GUI.Button(GUI.RectTransform(Vector2(0.08, 1), ui.targetRow.RectTransform), "-", GUI.Alignment.Center, "GUIButtonSmall")
    minus.ToolTip = "Меньше на 1 (Shift - на 10)"
    minus.OnClicked = function() setTarget(curTarget() - stepOf()) return true end
    ui.targetBox = GUI.TextBox(GUI.RectTransform(Vector2(0.16, 1), ui.targetRow.RectTransform), "")
    ui.targetBox.ToolTip = "Желаемое количество (пусто - без цели)"
    ui.targetBox.OnTextChangedDelegate = function(tb, text)
        if ui.syncTarget or ui.selEntry == nil then return true end
        local n = tonumber((tostring(text):gsub("%D", "")))
        Lists.setTarget(ui.selEntry.list, ui.selEntry.entry, n or 0)
        ui.lastSig, ui.lastRefresh = nil, -100
        return true
    end
    local plus = GUI.Button(GUI.RectTransform(Vector2(0.08, 1), ui.targetRow.RectTransform), "+", GUI.Alignment.Center, "GUIButtonSmall")
    plus.ToolTip = "Больше на 1 (Shift - на 10)"
    plus.OnClicked = function() setTarget(curTarget() + stepOf()) return true end
    local noT = GUI.Button(GUI.RectTransform(Vector2(0.16, 1), ui.targetRow.RectTransform), "Без цели", GUI.Alignment.Center, "GUIButtonSmall")
    noT.OnClicked = function() setTarget(0) return true end
    local rm = GUI.Button(GUI.RectTransform(Vector2(0.18, 1), ui.targetRow.RectTransform), "Убрать", GUI.Alignment.Center, "GUIButtonSmall")
    rm.ToolTip = "Убрать запись из списка"
    rm.OnClicked = function()
        local e = ui.selEntry
        if e ~= nil then
            Lists.remove(e.list, e.entry)
            print("[StorageTerminal] " .. e.name .. " убран из «" .. e.list .. "»")
        end
        ui.selEntry = nil
        showRow(ui.targetRow, false)
        ui.lastSig, ui.lastRefresh = nil, -100
        return true
    end
    showRow(ui.targetRow, false)

    -- строки окна и их высоты (как заданы при создании выше)
    ui.layRows = {
        { comp = head, h = 0.045 }, { comp = ui.summary, h = 0.03 }, { comp = tabsRow, h = 0.045 },
        { comp = ui.listRow, h = 0.04 }, { comp = ui.listOptRow, h = 0.035 }, { comp = ui.sortRow, h = 0.04 },
        { comp = ui.search, h = 0.045 }, { comp = ui.filterRow, h = 0.035 },
        { comp = ui.renameRow, h = 0.045 }, { comp = ui.targetRow, h = 0.045 },
    }
    ui.syncListUI()
    setTab("store")
    relayout()

    ------------------------------------------------ окно метки в руке
    ui.mark = GUI.Frame(GUI.RectTransform(Vector2(0.25, 0.12), ui.root.RectTransform, GUI.Anchor.CenterRight), "ItemUI")
    ui.mark.RectTransform.RelativeOffset = Vector2(0.008, 0)
    local ml = GUI.LayoutGroup(GUI.RectTransform(Vector2(0.92, 0.85), ui.mark.RectTransform, GUI.Anchor.Center))
    ml.Stretch = true
    ml.RelativeSpacing = 0.05
    GUI.TextBlock(GUI.RectTransform(Vector2(1, 0.3), ml.RectTransform), "Метка зоны: напиши текст и прикрепи к стене", C.zone, nil, GUI.Alignment.CenterLeft, true)
    ui.markText = GUI.TextBox(GUI.RectTransform(Vector2(1, 0.4), ml.RectTransform), "")
    ui.markText.OnTextChangedDelegate = function(tb, text)
        if ui.mode == "marker" and ui.held ~= nil then setLabelText(ui.held, text) end
        return true
    end
end

---------------------------------------------------------------- модель строк

local function qualityColor(q, default)
    local Q = QUALITY[q]
    return Q and Q.color or default
end

local function qualityTip(q)
    local Q = QUALITY[q]
    return Q and ("Качество: " .. Q.name) or nil
end

local function joinTip(...)
    local parts = {}
    for _, t in ipairs({ ... }) do if t ~= nil and t ~= "" then parts[#parts + 1] = t end end
    if #parts == 0 then return nil end
    return table.concat(parts, "\n")
end

local function listedTip(prefab, vkey)
    local ident = tostring(prefab.Identifier)
    local s = Lists.sets[ui.listName]
    if s ~= nil and s[ident] then return "В списке «" .. ui.listName .. "» весь тип, любое качество и прочность (Ctrl+клик - убрать)" end
    if Lists.has(ui.listName, ident, vkey) then return "В списке «" .. ui.listName .. "» именно этот вариант (Ctrl+клик - убрать)" end
    return nil
end

local function listedColor(prefab, default, vkey)
    if Lists.has(ui.listName, tostring(prefab.Identifier), vkey) then return C.listed end
    return default
end

-- цена за штуку для подписи; nil, если предмет не продаётся
local function priceTag(prefab)
    local p, store = unitPrice(prefab)
    if p == nil or p <= 0 then return nil end
    return money(p), store
end

local function leafRow(key, g, depth, info)
    info.vkey = info.vkey or g.key
    ui.lookup[key] = info
    local right, rc = "×" .. g.count, C.muted
    local cond, tip = nil, joinTip(qualityTip(g.quality), listedTip(g.prefab, g.key), badText(g.bad))
    if g.condN > 0 then
        local p = g.cond / g.condN
        if p < 99.5 or g.condMin < 99.5 then
            cond = p
            right = right .. "  " .. math.floor(p + 0.5) .. "%"
            rc = condColor(p)
            local t = "Прочность: " .. math.floor(p + 0.5) .. "%"
            if g.count > 1 then t = t .. " в среднем, минимум " .. math.floor(g.condMin + 0.5) .. "%" end
            tip = tip and (tip .. "\n" .. t) or t
        end
    end
    info.group = g
    local mk = markedCount(g.items)
    local isDest = anyDest(g.items)
    local tag, tagColor = priceTag(g.prefab), C.price
    if mk > 0 then tag, tagColor = "отмечено " .. mk, C.good end
    return {
        key = key, kind = "leaf", depth = depth, prefab = g.prefab, cond = cond, tip = tip,
        title = (isDest and "[ЦЕЛЬ] " or "") .. (mk > 0 and "[x] " or "") .. g.name
            .. ((not groupItems and g.items and slotIndex(g.items[1])) and ("  · яч. " .. slotIndex(g.items[1])) or ""),
        right = right, rightColor = rc,
        titleColor = isDest and C.zone or (mk > 0 and C.good) or listedColor(g.prefab, qualityColor(g.quality, C.leaf), g.key),
        tag = tag, tagColor = tagColor,
    }
end

local function emitNode(rows, node, depth, top, parentKey, searching)
    for _, s in ipairs(node.subs) do
        local vkey = s.key .. "#" .. s.quality .. "#" .. (s.band or 100)
        local key = parentKey .. ">" .. vkey .. (groupItems and "" or ("@" .. s.item.ID))
        local open = searching or ui.expanded[key]
        ui.lookup[key] = { kind = "sub", prefab = s.item.Prefab, top = top, vkey = vkey, node = s }
        local mk = markedCount(s.items)
        local isDest = anyDest(s.items)
        table.insert(rows, {
            key = key, kind = "sub", depth = depth, prefab = s.item.Prefab, expandable = true, open = open,
            title = (isDest and "[ЦЕЛЬ] " or "") .. (mk > 0 and "[x] " or "") .. s.name
                .. ((not groupItems and slotIndex(s.item)) and ("  · яч. " .. slotIndex(s.item)) or ""),
            titleColor = isDest and C.zone or (mk > 0 and C.good) or listedColor(s.item.Prefab, qualityColor(s.quality, C.text), vkey),
            tip = joinTip(qualityTip(s.quality), listedTip(s.item.Prefab, vkey), badText(s.bad)),
            tag = s.count > 1 and ("×" .. s.count) or nil, tagColor = C.text,
            right = tostring(s.total), cond = (s.band or 100) < 100 and s.band or nil,
        })
        if open then emitNode(rows, s, depth + 1, top, key, searching) end
    end
    for _, g in ipairs(node.leaves) do
        local key = parentKey .. ":" .. (g.gkey or g.key)
        table.insert(rows, leafRow(key, g, depth, { kind = "leaf", prefab = g.prefab, top = top }))
    end
end

local function buildModel(containers, markers)
    local rows, summary = {}, ""
    local q = ui.query
    ui.lookup = {}

    if ui.tab == "cfg" then
        local function opt(key, title, value, apply, tip, color)
            ui.lookup["cfg:" .. key] = { kind = "cfg", apply = apply }
            table.insert(rows, {
                key = "cfg:" .. key, kind = "leaf", depth = 0, title = title, titleColor = C.text,
                right = value, rightColor = color or C.accent, tip = tip,
            })
        end
        local function onoff(v) return v and "вкл" or "выкл" end
        local function toggle(field) return function() Settings[field] = not Settings[field] end end
        opt("color", "Цвет подсветки", PALETTE[Settings.color].name, function()
            Settings.color = Settings.color % #PALETTE + 1
        end, "Цвет меток, рамки, линии, пульса на карте и подсветки ячеек", hl())
        opt("markers", "Метки над шкафами с выбранным предметом", onoff(Settings.markers), toggle("markers"),
            "Ромб с названием, количеством и расстоянием над каждым шкафом, где лежит предмет")
        opt("slots", "Подсветка ячеек в открытых шкафах", onoff(Settings.slots), toggle("slots"),
            "Открыл шкаф - ячейка с выбранным предметом мигает; рюкзаки и ящики с ним внутри обведены тоньше")
        opt("line", "Линия от тебя до выбранного шкафа", onoff(Settings.line), toggle("line"))
        opt("ownSub", "Всегда своя лодка", onoff(Settings.ownSub), function()
            Settings.ownSub = not Settings.ownSub
            forceOwnSub = Settings.ownSub
        end, "Вкл: показывать свою подлодку, даже стоя на аванпосте или в чужом судне. Выкл: ту, где стоишь")
        opt("storeBoxes", "Магазин: «на борту» с запасом ящиков", onoff(Settings.storeBoxes), toggle("storeBoxes"),
            "Ящики Item IO хранят запас числом, и магазин его не видит (7 вместо 206). Вкл - в окне покупки показывается полное количество")
        opt("native", "Подхватывать поиск мини-карты", onoff(Settings.native), toggle("native"),
            "Набрал предмет в строке поиска мини-карты - терминал выбирает его, как будто ты кликнул сам")
        local lingerText = Settings.linger < 0 and "пока не снимешь" or (Settings.linger == 0 and "сразу гаснут" or (Settings.linger .. " с"))
        opt("termpos", "Позиция окна терминала", (Settings.termX == 0 and Settings.termY == 0) and "на месте" or "сдвинуто - сбросить",
            function()
                Settings.termX, Settings.termY = 0, 0
                pcall(function() ui.term.RectTransform.ScreenSpaceOffset = Point(0, 0) end)
            end, "Окно можно таскать за рамку и полосу сверху. Клик здесь - вернуть на место")
        opt("linger", "Метки после того, как убрал терминал", lingerText, function()
            local idx = 1
            for i, v in ipairs(LINGER_CHOICES) do if v == Settings.linger then idx = i end end
            Settings.linger = LINGER_CHOICES[idx % #LINGER_CHOICES + 1]
        end, "Сколько метки и подсветка остаются видны без терминала в руке")
        summary = "Клик по строке меняет значение. Сохраняется в settings.txt мода."
            .. (ui.pick and ("  ·  выбрано: " .. ui.pick.name) or "")

    elseif ui.tab == "move" then
        -- пересчёт только при изменении отметок/цели/пресета, а по новым данным - не чаще раза в 5 с
        local dk = {}
        for _, d in ipairs(destItems()) do dk[#dk + 1] = d.ID end
        local pr = ui.preset
        local key = ui.markVersion .. "|" .. table.concat(dk, ",") .. "|" .. tostring(pr and pr.name) .. "|"
            .. tostring(pr and pr.to) .. "|" .. tostring(pr and pr.limit)
        local sc = ui.simCache
        local nowT = Timer.GetTime()
        local res, groupsR
        if sc ~= nil and sc.key == key and (sc.version == cache.version or nowT - sc.t < 5) then
            res, groupsR = sc.res, sc.groupsR
        else
            res = simulateTransfer()
        end
        local function act(key, title, right, apply, tip, color)
            ui.lookup["mv:" .. key] = { kind = "cfg", apply = apply }
            table.insert(rows, { key = "mv:" .. key, kind = "head", depth = 0, title = title, titleColor = color or C.text,
                right = right, rightColor = C.accent, tip = tip })
        end
        -- пресеты: клик - применить, Shift+клик - настроить, Ctrl+клик - удалить
        local PR = ui.PR
        for i, p in ipairs(PR.list) do
            local active = ui.preset == p
            act("pr" .. i, (active and "> " or "") .. "Пресет: " .. p.name, active and "отменить" or "применить", function()
                if ctrlHeld() then
                    table.remove(PR.list, i)
                    if ui.preset == p then ui.preset = nil end
                    if ui.presetEdit == p then ui.presetEdit = nil end
                    PR.save()
                elseif shiftHeld() then
                    ui.presetEdit = (ui.presetEdit == p) and nil or p
                elseif ui.preset == p then
                    -- повторный клик по активному - отменить: снять его отметки и цель
                    ui.preset, ui.dest, ui.jobMsg = nil, nil, nil
                    clearMarks()
                else
                    PR.apply(p)
                end
            end, PR.describe(p) .. "\nКлик - применить (отметит предметы и выставит цель), по активному - отменить\nShift+клик - настроить, Ctrl+клик - удалить",
                active and C.accent or C.text)
            if ui.presetEdit == p then
                local function field(key, title, value, apply, tip)
                    ui.lookup["mv:pe" .. key] = { kind = "cfg", apply = function() apply() PR.save() end }
                    table.insert(rows, { key = "mv:pe" .. key, kind = "leaf", depth = 1, title = title, titleColor = C.muted,
                        right = value, rightColor = C.zone, tip = tip })
                end
                field("cond", "Прочность", PR.COND[p.cond], function() p.cond = PR.cycle(PR.COND_ORDER, p.cond) end,
                    "Клик - следующий вариант")
                field("from", "Откуда", PR.FROM[p.from], function() p.from = PR.cycle(PR.FROM_ORDER, p.from) end,
                    "Клик - следующий вариант")
                local dn = 0
                for _ in pairs(p.dest) do dn = dn + 1 end
                field("to", "Куда", PR.TO[p.to] .. (p.to == "dest" and (" (" .. dn .. " шт)") or ""), function()
                    local cur = destItems()
                    if p.to == "itembox" and #cur > 0 then
                        p.to, p.dest = "dest", {}
                        for _, d in ipairs(cur) do p.dest[#p.dest + 1] = d.ID end
                    elseif p.to == "dest" then
                        p.to = "itembox"
                    end
                end, "Клик: «Item Box по типу» <-> текущая цель (выбери её Alt+клик в «Хранилищах»)")
                local tn = 0
                for _ in pairs(p.types) do tn = tn + 1 end
                field("types", "Типы предметов", tn == 0 and "все" or (tn .. " шт"), function()
                    p.types = {}
                    for _, m in pairs(ui.marked) do if not m.item.Removed then p.types[idOf(m.item)] = true end end
                end, "Клик - взять типы из текущих отметок (нет отметок - все типы)")
                field("limit", "Лимит за запуск", p.limit == 0 and "все" or (p.limit .. " шт"), function()
                    p.limit = PR.cycle(PR.LIMITS, p.limit)
                end, "Сколько предметов переносить за один запуск. Клик - следующее значение")
            end
        end
        act("prsave", "Сохранить текущее как пресет", "сохранить", function()
            local name = tostring(ui.search.Text or ""):gsub("^%s+", ""):gsub("%s+$", "")
            if name == "" then name = "Пресет " .. (#PR.list + 1) end
            ui.presetEdit = PR.fromCurrent(name)
            ui.search.Text = ""
        end, "Типы - из отметок, прочность - по отметкам, цель - текущая (нет цели - «Item Box по типу»).\nИмя - из строки поиска", C.good)

        local dl = destItems()
        local dest = dl[1]
        local destSlots = {}
        for i, d in ipairs(dl) do destSlots[#destSlots + 1] = "#" .. i .. (slotIndex(d) and ("=яч." .. slotIndex(d)) or "") end
        if ui.preset ~= nil and ui.preset.to == "itembox" then
            dest = nil
            act("dest", "Цель: Item Box по типу", "", function() end, "Каждый предмет - в ящик Item IO своего типа, где есть место", C.zone)
        else
        act("dest", dest and ("Цель: " .. itemPath(dest, true) .. (#dl > 1 and ("  (" .. #dl .. " шт: " .. table.concat(destSlots, ", ") .. ")") or "")) or "Цель не выбрана",
            dest and "сбросить" or "", function() ui.dest = nil end,
            "Цель - Alt+клик по хранилищу или контейнеру во вкладке «Хранилища»", dest and C.zone or C.muted)
        end
        act("clear", "Отмечено: " .. res.total, res.total > 0 and "снять все" or "", function() clearMarks() end,
            "Отметки - Shift+клик по группе, контейнеру или «На полу» во вкладке «Хранилища»", C.good)
        -- исполнитель и запуск
        local bots = crewBots()
        local moverName = "ближайший"
        for _, b in ipairs(bots) do if ui.moverID ~= nil and b.ID == ui.moverID then moverName = tostring(b.Name) end end
        if ui.job == nil then
            act("bot", "Исполнитель: " .. moverName, #bots .. " бот.", function()
                -- по кругу: ближайший -> каждый бот -> ближайший
                if #bots == 0 then ui.moverID = nil return end
                local idx = 0
                for i, b in ipairs(bots) do if b.ID == ui.moverID then idx = i end end
                ui.moverID = (idx < #bots) and bots[idx + 1].ID or nil
            end, "Клик - следующий член экипажа. «Ближайший» - тот, кто ближе к первому предмету", C.text)
            if res.ok > 0 then
                act("go", "Начать перенос: " .. res.ok .. " шт", "старт", function() startJob() end,
                    "Бот соберёт предметы (до 8 за ходку), отнесёт к хранилищу цели, мод разложит по ячейкам. Нет места - стоп", C.accent)
            end
        else
            local j = ui.job
            local phase = j.paused and "пауза (ты управляешь им)"
                or ({ pick = "собирает", approach = "идёт за предметом", take = "берёт", going = "несёт" })[j.phase] or j.phase
            act("stop", "Переносит " .. tostring(j.bot.Name) .. ": " .. j.done .. "/" .. j.total .. "  ·  " .. phase
                .. (#j.carried > 0 and (" (" .. #j.carried .. " в руках)") or ""), "остановить",
                function() stopJob("остановлено: перенесено " .. j.done .. " из " .. j.total) end,
                "Остановить: бот бросит задачу, принесённое останется у него", C.warn)
        end
        if ui.jobMsg ~= nil then
            act("msg", ui.jobMsg.text, "", function() ui.jobMsg = nil end, "Клик - скрыть", ui.jobMsg.failed and C.bad or C.good)
        end
        -- строки: подряд идущие одинаковые (тип, качество, прочность, откуда, статус, ячейка) - одной строкой
        if groupsR == nil then
        groupsR = {}
        local last = nil
        for _, r in ipairs(res.items) do
            local it = r.item
            -- подряд идущие одинаковые предметы в один контейнер и в соседние (или ту же) ячейки - одной строкой
            local gk = leafKey(idOf(it), it.Quality, itemCond(it)) .. "|" .. itemPath(it) .. "|" .. r.status .. "|" .. tostring(r.destN)
            local adjacent = last ~= nil and last.gk == gk
                and (r.slot == nil or r.slot == last.slotTo or r.slot == last.slotTo + 1)
            if adjacent then
                last.n = last.n + 1
                if r.slot ~= nil then last.slotTo = r.slot end
            else
                last = { gk = gk, r = r, n = 1, slotFrom = r.slot, slotTo = r.slot }
                groupsR[#groupsR + 1] = last
            end
        end
        ui.simCache = { key = key, version = cache.version, t = nowT, res = res, groupsR = groupsR }
        end
        local STATUS = {
            ok = { "ок", C.good }, nofit = { "не влезет - стоп", C.bad }, stopped = { "после остановки", C.bad },
            self = { "это сама цель", C.warn }, already = { "уже там", C.muted }, nodest = { "нет цели", C.muted },
            limit = { "сверх лимита", C.muted }, nobox = { "нет Item Box с местом", C.muted },
        }
        -- «нет Item Box с местом» - свёрнуты в одну раскрываемую строку внизу
        local mainG, noboxG, noboxN = {}, {}, 0
        for _, gr in ipairs(groupsR) do
            if gr.r.status == "nobox" then
                noboxG[#noboxG + 1] = gr
                noboxN = noboxN + gr.n
            else
                mainG[#mainG + 1] = gr
            end
        end
        local function emitGroup(idx, gr, depth)
            local it, r = gr.r.item, gr.r
            local st = STATUS[r.status] or { r.status, C.muted }
            local band = condBand(itemCond(it))
            local slots = ""
            if r.status == "ok" then
                slots = (gr.slotFrom == gr.slotTo) and ("ячейка " .. (gr.slotFrom + 1))
                    or ("ячейки " .. (gr.slotFrom + 1) .. "-" .. (gr.slotTo + 1))
            end
            local destTag = ""
            if #dl > 1 and r.dest ~= nil then
                destTag = "#" .. r.destN .. (slotIndex(r.dest) and (" (яч. " .. slotIndex(r.dest) .. ")") or "") .. ", "
            end
            local where = r.status == "ok" and ("> " .. destTag .. slots) or st[1]
            local key = "mvi:" .. idx .. ":" .. gr.gk .. ":" .. tostring(gr.slotFrom)
            ui.lookup[key] = { kind = "sum", prefab = it.Prefab, nearest = ownerItem(it) or it }
            table.insert(rows, {
                key = key, kind = "leaf", depth = depth, prefab = it.Prefab, cond = band < 100 and band or nil,
                title = tostring(it.Name) .. (gr.n > 1 and ("  ×" .. gr.n) or "") .. (band < 100 and ("  " .. band .. "%") or ""),
                titleColor = qualityColor(it.Quality, C.text),
                tag = where, tagColor = st[2],
                right = r.status == "ok" and "ок" or "", rightColor = st[2],
                tip = gr.tip,
            })
            -- подсказка считается один раз (пути - обращения к игре), дальше из кэша группы
            if gr.tip == nil then
                gr.tip = "Откуда: " .. itemPath(it) .. "\nКуда: " .. ((r.dest or dest) and itemPath(r.dest or dest, true) or "-")
                    .. (r.status == "ok" and (", " .. slots) or ("\n" .. st[1]))
                rows[#rows].tip = gr.tip
            end
        end
        local function emitList(list, depth, prefix)
            local shownN = math.min(#list, 150)
            for idx = 1, shownN do emitGroup(prefix .. idx, list[idx], depth) end
            if #list > shownN then
                table.insert(rows, { key = "mv:more" .. prefix, kind = "leaf", depth = depth,
                    title = "... и ещё " .. (#list - shownN) .. " строк", titleColor = C.muted,
                    tip = "Список обрезан, чтобы не тормозить. Перенос пойдёт по всем" })
            end
        end
        emitList(mainG, 1, "m")
        if #noboxG > 0 then
            local open = ui.expanded["mv:nobox"] == true
            ui.lookup["mv:nobox"] = { kind = "room" }
            table.insert(rows, { key = "mv:nobox", kind = "head", depth = 0, expandable = true, open = open,
                title = "Нет Item Box с местом: " .. #noboxG .. " поз. (" .. noboxN .. " шт)", titleColor = C.muted,
                tip = "Предметы, для которых нет подходящего ящика Item IO: другой тип или качество, частично использованные (не стыкуются), ящики полны. Клик - раскрыть" })
            if open then emitList(noboxG, 1, "n") end
        end
        if res.total == 0 then
            summary = "Shift+клик в «Хранилищах» - отметить, Alt+клик - выбрать цель"
        elseif dest == nil and not (ui.preset ~= nil and ui.preset.to == "itembox") then
            summary = "Отмечено " .. res.total .. " шт. Выбери цель: Alt+клик по хранилищу"
        else
            summary = "Влезет " .. res.ok .. " из " .. res.total
                .. (res.nofit > 0 and ("  ·  место кончится, остановка: ещё " .. (res.nofit + res.stopped) .. " шт не поедут") or "")
                .. (res.skipped > 0 and ("  ·  пропуск " .. res.skipped) or "")
                .. (res.limited > 0 and ("  ·  сверх лимита " .. res.limited) or "")
        end

    elseif ui.tab == "zones" then
        for _, m in ipairs(markers) do
            if q == "" or lower(m.text):find(q, 1, true) then
                local key = "m" .. m.item.ID
                ui.lookup[key] = { kind = "marker", item = m.item }
                table.insert(rows, {
                    key = key, kind = "head", depth = 0, prefab = m.item.Prefab, dist = m.d,
                    title = m.text ~= "" and m.text or "(без текста)", titleColor = C.zone,
                    tag = hullName(m.hull), tagColor = C.muted,
                })
            end
        end
        summary = "Меток: " .. #markers .. "  ·  выбери, чтобы переименовать"

    elseif ui.tab == "sum" then
        local totals, list = {}, {}
        for _, c in ipairs(containers) do
            for key, f in pairs(c.flat) do
                local t = totals[key]
                if t == nil then
                    t = { key = key, name = f.name, lname = lower(f.name), prefab = f.prefab, quality = f.quality, band = f.band or 100,
                        count = 0, places = 0, nearest = c.item, nd = c.d }
                    totals[key] = t
                    table.insert(list, t)
                end
                t.count = t.count + f.count
                t.places = t.places + 1
                if c.d < t.nd then t.nearest, t.nd = c.item, c.d end
            end
        end
        local srt = SUM_SORTS[Settings.sumSort] or SUM_SORTS[1]
        local unitCache = {}
        for _, t in ipairs(list) do
            local id = tostring(t.prefab.Identifier)
            if unitCache[id] == nil then unitCache[id] = { (unitPrice(t.prefab)) } end
            t.unit = unitCache[id][1] or 0
            t.value = t.unit * t.count
            t.sortKey = srt.key(t)
        end
        table.sort(list, function(a, b)
            if a.sortKey ~= b.sortKey then return a.sortKey < b.sortKey end
            if a.name ~= b.name then return a.name < b.name end
            if a.quality ~= b.quality then return a.quality > b.quality end
            if a.band ~= b.band then return a.band > b.band end
            return a.count > b.count
        end)
        local shown, totalValue = 0, 0
        for _, t in ipairs(list) do
            if q == "" or t.lname:find(q, 1, true) then
                shown = shown + 1
                totalValue = totalValue + t.value
                local key = "p" .. t.key
                ui.lookup[key] = { kind = "sum", prefab = t.prefab, nearest = t.nearest, vkey = t.key }
                local places = t.places == 1 and "1 место" or (t.places .. " мест")
                local price = t.unit > 0 and money(t.unit) or nil
                if price ~= nil and Settings.sumSort == 3 and t.count > 1 then price = price .. " = " .. money(t.value) end
                local right, rc, cond, tip = "×" .. t.count, C.accent, nil, joinTip(qualityTip(t.quality), listedTip(t.prefab, t.key))
                if t.band < 100 then
                    cond = t.band
                    right = right .. "  " .. t.band .. "%"
                    rc = condColor(t.band)
                    local ct = "Прочность / заряд: " .. t.band .. "%"
                    tip = tip and (tip .. "\n" .. ct) or ct
                end
                table.insert(rows, {
                    key = key, kind = "leaf", depth = 0, prefab = t.prefab, cond = cond, tip = tip,
                    title = t.name, titleColor = listedColor(t.prefab, qualityColor(t.quality, C.text), t.key),
                    tag = price and (places .. "  ·  " .. price) or places, tagColor = C.muted,
                    right = right, rightColor = rc,
                })
            end
        end
        summary = "Типов предметов: " .. shown .. "  ·  всё вместе ≈ " .. money(totalValue)
            .. "  ·  клик - на карте, Ctrl+клик - в «" .. ui.listName .. "»"

    elseif ui.tab == "sale" then
        local set = Lists.sets[ui.listName] or {}
        local tg = Lists.targets[ui.listName] or {}
        local o = Lists.opt(ui.listName)
        local stores = o.prices and getStores() or nil
        local agg, order = {}, {}
        for _, c in ipairs(containers) do
            local seenHere = {}
            for fkey, f in pairs(c.flat) do
                local ident = tostring(f.prefab.Identifier)
                -- запись списка, под которую подходит предмет: весь тип важнее точного варианта
                local entry = (set[ident] and ident) or (set[fkey] and fkey) or nil
                if entry ~= nil then
                    local a = agg[entry]
                    if a == nil then
                        local name = f.name .. (entry ~= ident and variantLabel(entry) or "")
                        a = { ident = ident, entry = entry, name = name, lname = lower(name), prefab = f.prefab,
                            count = 0, sellable = 0, places = 0, nearest = c.item, nd = c.d }
                        agg[entry] = a
                        order[#order + 1] = a
                    end
                    a.count = a.count + f.count
                    a.sellable = a.sellable + (f.sellable or 0)
                    mergeBad(a, f)
                    if not seenHere[entry] then
                        seenHere[entry] = true
                        a.places = a.places + 1
                        if c.d < a.nd then a.nearest, a.nd = c.item, c.d end
                    end
                end
            end
        end
        -- записи, которых сейчас нет на лодке (вариант, перекрытый типом целиком, не показываем)
        for entry in pairs(set) do
            local ident = identOfKey(entry)
            if agg[entry] == nil and not (entry ~= ident and set[ident]) then
                local pf = safe(function() return ItemPrefab.Find(nil, ident) end)
                local name = (pf and tostring(pf.Name) or ident) .. (entry ~= ident and variantLabel(entry) or "")
                local a = { ident = ident, entry = entry, prefab = pf, name = name, lname = lower(name),
                    count = 0, sellable = 0, places = 0, absent = true }
                agg[entry] = a
                order[#order + 1] = a
            end
        end
        for _, a in ipairs(order) do
            a.target = o.targets and tg[a.entry] or nil
            a.short = a.target ~= nil and a.count < a.target
        end
        table.sort(order, function(x, y)
            if o.targets and x.short ~= y.short then return x.short end
            if o.targets and x.short and y.short then
                local fx, fy = x.count / x.target, y.count / y.target
                if fx ~= fy then return fx < fy end
            end
            return x.name < y.name
        end)

        local totalBest, totalCount, shortN, shortSum = 0, 0, 0, 0
        local storeTotals = {}
        for _, a in ipairs(order) do
            if a.short then shortN, shortSum = shortN + 1, shortSum + (a.target - a.count) end
            if q == "" or a.lname:find(q, 1, true) then
                local tipLines = {}
                local tag, tagColor = nil, C.muted
                if o.prices and a.prefab ~= nil then
                    local unit, bestStore = unitPrice(a.prefab)
                    local value = (unit or 0) * a.sellable
                    totalBest = totalBest + value
                    totalCount = totalCount + a.sellable
                    if stores ~= nil then
                        for _, st in ipairs(stores) do
                            local pr = storePrice(st, a.prefab)
                            storeTotals[st.id] = (storeTotals[st.id] or 0) + (pr or 0) * a.sellable
                            tipLines[#tipLines + 1] = st.name .. ": " .. money(pr) .. (st == bestStore and "  <- лучше всех" or "")
                        end
                    else
                        tipLines[#tipLines + 1] = "Базовая цена: " .. money(unit) .. " (у аванпоста покажу цены торговцев)"
                    end
                    if not a.absent then
                        tag, tagColor = (bestStore and (bestStore.name .. "  ·  ") or "") .. money(value), C.price
                    end
                elseif not a.absent then
                    tag = a.places == 1 and "1 место" or (a.places .. " мест")
                end
                local right, rc, cond = nil, C.accent, nil
                if a.target ~= nil then
                    right = a.count .. " / " .. a.target
                    cond = math.min(100, 100 * a.count / a.target)
                    rc = a.count >= a.target and C.good or (a.count == 0 and C.bad or C.warn)
                    tipLines[#tipLines + 1] = a.count >= a.target and ("Желательно " .. a.target .. " - хватает")
                        or ("Желательно " .. a.target .. " - не хватает " .. (a.target - a.count))
                elseif a.absent then
                    right, rc = "нет на лодке", C.muted
                elseif o.prices and a.sellable ~= a.count then
                    right, rc = "×" .. a.sellable .. " из " .. a.count, C.warn
                else
                    right = "×" .. a.count
                end
                if a.entry ~= a.ident then
                    tipLines[#tipLines + 1] = "Только этот вариант (качество и прочность)"
                else
                    tipLines[#tipLines + 1] = "Любое качество и прочность"
                end
                if not a.absent then
                    tipLines[#tipLines + 1] = a.places == 1 and "Лежит в 1 месте" or ("Лежит в " .. a.places .. " местах")
                end
                tipLines[#tipLines + 1] = (o.targets and "Клик - показать и задать желаемое" or "Клик - показать") .. ", Ctrl+клик - убрать из списка"
                local key = "s" .. a.entry
                local vk = a.entry ~= a.ident and a.entry or nil
                ui.lookup[key] = { kind = "sale", prefab = a.prefab, nearest = a.nearest, ident = a.ident, vkey = vk,
                    entry = a.entry, name = a.name }
                table.insert(rows, {
                    key = key, kind = "leaf", depth = 0, prefab = a.prefab, cond = cond,
                    title = a.name, titleColor = a.absent and C.muted or C.listed,
                    tag = tag, tagColor = tagColor, right = right, rightColor = rc,
                    tip = joinTip(table.concat(tipLines, "\n"), o.prices and badText(a.bad) or nil),
                })
            end
        end

        local parts = { "«" .. ui.listName .. "»: " .. #order .. " поз." }
        if o.targets then
            parts[#parts + 1] = shortN == 0 and "всего хватает" or ("не хватает " .. shortN .. " поз. (" .. shortSum .. " шт)")
        end
        if o.prices then
            if stores ~= nil then
                local best, bestTotal = nil, -1
                for _, st in ipairs(stores) do
                    local t = storeTotals[st.id] or 0
                    if t > bestTotal then best, bestTotal = st, t end
                end
                local txt = totalCount .. " шт на " .. money(totalBest)
                if best ~= nil then
                    txt = txt .. ", одному: " .. best.name .. " " .. money(bestTotal)
                    if best.balance ~= nil and best.balance < bestTotal then txt = txt .. " (у него " .. money(best.balance) .. ")" end
                end
                parts[#parts + 1] = txt
            else
                parts[#parts + 1] = totalCount .. " шт ≈ " .. money(totalBest)
            end
        end
        summary = table.concat(parts, "  ·  ")
        if next(set) == nil then
            summary = "Список «" .. ui.listName .. "» пуст. Ctrl+клик по предмету в «Хранилищах» или «Сводке» - добавить ("
                .. (o.strict and "точный вариант" or "тип целиком") .. ")."
        end

    else
        -- Верхний уровень - отсеки (порядок по ближайшему хранилищу: containers уже по расстоянию),
        -- внутри - хранилища и «На полу», дальше их содержимое по дереву.
        local shown, items = 0, 0
        local rooms, roomOrder = {}, {}
        for _, c in ipairs(containers) do
            local headerMatch = q ~= "" and (c.node.lname:find(q, 1, true) or lower(c.zone):find(q, 1, true)
                or lower(c.where or ""):find(q, 1, true))
            local node, n = c.node, c.node.total
            if q ~= "" and not headerMatch then node, n = filterNode(c.node, q) end
            if node ~= nil then
                local hk = c.hull and c.hull.ID or -1
                local room = rooms[hk]
                if room == nil then
                    room = { key = "h" .. hk, name = (c.where ~= nil and c.where ~= "") and c.where or "Без отсека",
                        list = {}, total = 0, d = c.d, item = c.item }
                    rooms[hk] = room
                    roomOrder[#roomOrder + 1] = room
                end
                table.insert(room.list, { c = c, node = node, n = n, headerMatch = headerMatch })
                room.total = room.total + n
            end
        end
        if not ui.groupRooms then
            -- без группировки: хранилища плоским списком по расстоянию, пол - «На полу · отсек»
            roomOrder = {}
            for _, c in ipairs(containers) do
                local headerMatch = q ~= "" and (c.node.lname:find(q, 1, true) or lower(c.zone):find(q, 1, true)
                    or lower(c.where or ""):find(q, 1, true))
                local node, n = c.node, c.node.total
                if q ~= "" and not headerMatch then node, n = filterNode(c.node, q) end
                if node ~= nil then
                    shown, items = shown + 1, items + n
                    local key = c.floor and ("fh" .. (c.hull and c.hull.ID or -1)) or ("c" .. c.item.ID)
                    local csearch = q ~= "" and not headerMatch
                    local open = ui.expanded[key] or csearch
                    ui.lookup[key] = { kind = "head", item = c.item, floor = c.floor, floorItems = c.floorItems }
                    local tint = c.tint
                    table.insert(rows, {
                        key = key, kind = "head", depth = 0, prefab = c.item.Prefab, dist = c.d,
                        tint = (not isWhite(tint)) and tint or nil,
                        expandable = n > 0, open = open, titleColor = c.floor and C.warn or nil,
                        title = (c.floor and ("На полу · " .. (c.where or "")) or c.name)
                            .. "  (" .. (csearch and (n .. "/" .. c.node.total) or tostring(c.node.total)) .. ")",
                        tag = c.zone ~= "" and c.zone or (not c.floor and c.where or nil), tagColor = c.zone ~= "" and C.zone or C.muted,
                    })
                    if open then emitNode(rows, node, 1, c.item, key, csearch) end
                end
            end
        end
        for _, room in ipairs(roomOrder) do
            local searching = q ~= ""
            local ropen = ui.expanded[room.key] or searching
            ui.lookup[room.key] = { kind = "room", item = room.item }
            local floorN = 0
            for _, e in ipairs(room.list) do if e.c.floor then floorN = floorN + e.n end end
            table.insert(rows, {
                key = room.key, kind = "head", depth = 0, prefab = room.item.Prefab, dist = room.d,
                expandable = true, open = ropen, titleColor = C.accent,
                title = room.name .. "  (" .. room.total .. ")",
                tag = (#room.list - (floorN > 0 and 1 or 0)) .. " хран." .. (floorN > 0 and ("  ·  на полу " .. floorN) or ""),
                tagColor = floorN > 0 and C.warn or C.muted,
            })
            if ropen then
                for _, e in ipairs(room.list) do
                    local c, node, n = e.c, e.node, e.n
                    shown = shown + 1
                    items = items + n
                    local key = c.floor and ("f" .. room.key) or ("c" .. c.item.ID)
                    local csearch = q ~= "" and not e.headerMatch
                    local open = ui.expanded[key] or csearch
                    ui.lookup[key] = { kind = "head", item = c.item, floor = c.floor, floorItems = c.floorItems }
                    local isDest = not c.floor and isDestItem(c.item)
                    local tint = c.tint
                    local tip = c.floor and "Предметы, лежащие на полу этого отсека"
                        or ((c.zone ~= "" and ("Зона: " .. c.zone) or ""))
                    if not c.floor and not isWhite(tint) then
                        tip = tip .. string.format("\nЦвет: #%02X%02X%02X", tint.R, tint.G, tint.B)
                    end
                    table.insert(rows, {
                        key = key, kind = "leaf", depth = 1, prefab = c.item.Prefab, dist = c.d,
                        tint = (not isWhite(tint)) and tint or nil,
                        expandable = n > 0, open = open,
                        titleColor = isDest and C.zone or (c.floor and C.warn or C.text),
                        title = (isDest and "[ЦЕЛЬ] " or "") .. c.name .. "  (" .. (csearch and (n .. "/" .. c.node.total) or tostring(c.node.total)) .. ")",
                        tag = c.zone ~= "" and c.zone or nil, tagColor = C.zone,
                        tip = tip ~= "" and tip or nil,
                    })
                    if open then emitNode(rows, node, 2, c.item, key, csearch) end
                end
            else
                for _, e in ipairs(room.list) do shown, items = shown + 1, items + e.n end
            end
        end
        summary = (ui.groupRooms and ("Отсеков: " .. #roomOrder .. "  ·  ") or "") .. "хранилищ: " .. shown .. "  ·  предметов: " .. items
            .. (q ~= "" and "" or "  ·  клик: раскрыть и показать")
    end
    return rows, summary
end

local function signature(rows)
    -- версия списков и имя текущего: смена отметки «в списке» меняет цвет строк
    local parts = { ui.tab .. "|" .. Lists.version .. "|" .. ui.listName .. "|" .. (ui.markVersion or 0) }
    for _, r in ipairs(rows) do
        parts[#parts + 1] = r.key .. "\1" .. r.title .. "\1" .. (r.right or "") .. "\1" .. (r.tag or "") .. (r.open and "o" or "")
    end
    table.sort(parts)
    return table.concat(parts, "\2")
end

local function setText(tb, text)
    if tostring(tb.Text) ~= text then tb.Text = text end
end

local function rebuildList(rows)
    local scroll = ui.list.BarScroll
    ui.list.Content.ClearChildren()
    ui.rows = {}
    for _, r in ipairs(rows) do
        if r.dist ~= nil then r.right = meters(r.dist) end
        local frame, right = makeRow(r)
        ui.rows[r.key] = { frame = frame, right = right, hasDist = r.dist ~= nil }
    end
    ui.list.BarScroll = scroll
end

-- Тот же состав: только расстояния и порядок, без пересоздания строк.
local function updateList(rows)
    local order = {}
    for _, r in ipairs(rows) do
        local entry = ui.rows[r.key]
        if entry ~= nil and entry.hasDist then setText(entry.right, meters(r.dist)) end
        order[#order + 1] = r.key
    end
    if not ui.liveSort then return end
    local orderSig = table.concat(order, ",")
    if orderSig ~= ui.lastOrder then
        local scroll = ui.list.BarScroll
        for _, key in ipairs(order) do
            local entry = ui.rows[key]
            if entry ~= nil then entry.frame.RectTransform.SetAsLastChild() end
        end
        ui.list.BarScroll = scroll
    end
    ui.lastOrder = orderSig
end

local function refresh()
    -- метки выбранного предмета: пересчёт после каждой новой сборки данных (забрал предмет - метка гаснет)
    if ui.pick ~= nil and ui.pickVersion ~= cache.version then
        ui.markers = containersWith(ui.pick.ident, ui.pick.vkey)
        ui.pickVersion = cache.version
    end
    local containers, markers = collect(ui.showMachines, ui.showEmpty)
    local sub = currentSub()
    setText(ui.title, "Склад" .. (sub and ("  ·  " .. tostring(sub.Info and sub.Info.DisplayName or sub.Name)) or ""))

    local rows, summary = buildModel(containers, markers)
    setText(ui.summary, summary)
    local sig = signature(rows)
    if sig ~= ui.lastSig or ui.rows == nil then
        rebuildList(rows)
        ui.lastSig = sig
        local order = {}
        for _, r in ipairs(rows) do order[#order + 1] = r.key end
        ui.lastOrder = table.concat(order, ",")
    else
        updateList(rows)
    end
end

---------------------------------------------------------------- хуки

local ok, err = pcall(build)
if not ok then print("[StorageTerminal] build error: " .. tostring(err)) end

---------------------------------------------------------------- магазин: «на борту» с запасом ящиков Item IO
-- Магазин считает «на борту» только настоящие предметы. Ящик Item IO держит в ячейке одну неполную
-- стопку, а остальное хранит числом (currentItemCount) - магазин его не видит (7 свинца вместо 206).
-- После Store.UpdateOwnedItems (раз в 1,5 с, пока открыт магазин) добавляем этот запас к счётчику.
-- Только отображение: продажа и покупка не трогаются.
local storeOwned = { ok = false, boxes = nil, boxesAt = -100, reported = false, logN = 0 }

-- разбор работы патча в файл storeowned.log в папке мода (консоль не видно, а ошибки нужны)
local STORE_LOG = MOD_PATH and (tostring(MOD_PATH) .. "/storeowned.log") or nil
local storeLogLines = {}
local function slog(msg)
    storeLogLines[#storeLogLines + 1] = string.format("%.1f  %s", Timer.GetTime(), tostring(msg))
    if #storeLogLines > 200 then table.remove(storeLogLines, 1) end
    if STORE_LOG then pcall(function() File.Write(STORE_LOG, table.concat(storeLogLines, "\n") .. "\n") end) end
end

local okReg, errReg = pcall(function()
    local dStore = LuaUserData.RegisterType("Barotrauma.Store")
    LuaUserData.MakePropertyAccessible(dStore, "OwnedItems")
    -- Add у ItemQuantity публичный: MakeMethodAccessible ищет только закрытые и на нём падает
    LuaUserData.RegisterType("Barotrauma.Store+ItemQuantity")
    LuaUserData.RegisterType("System.Collections.Generic.Dictionary`2[Barotrauma.ItemPrefab,Barotrauma.Store+ItemQuantity]")
    storeOwned.ok = true
end)
slog("регистрация типов магазина: " .. (okReg and "ок" or ("ОШИБКА " .. tostring(errReg))))

local function boxOwnedByCrew(item)
    local main = Submarine.MainSub
    if main == nil then return false end
    local root = safe(function() return item.GetRootInventoryOwner() end)
    if root ~= nil and root ~= item and safe(function() return root.IsHuman end, false) then
        -- ящик в инвентаре своего экипажа
        return safe(function() return root.TeamID == main.TeamID end, false)
    end
    local sub = item.Submarine
    if sub == nil then return false end
    if sub.ID == main.ID then return true end
    -- шаттлы и прочие лодки своей команды (не аванпост)
    return safe(function() return sub.TeamID == main.TeamID and sub.Info.Type == SubmarineType.Player end, false)
end

-- список ящиков: полный обход предметов дорогой, поэтому не чаще раза в 20 с
local function storeBoxes(now)
    if storeOwned.boxes ~= nil and now - storeOwned.boxesAt < 20 then return storeOwned.boxes end
    local out = {}
    for item in each(Item.ItemList) do
        if item ~= nil and not item.Removed and isItemBox(item) and boxOwnedByCrew(item) then
            out[#out + 1] = item
        end
    end
    storeOwned.boxes, storeOwned.boxesAt = out, now
    slog("ящиков Item IO на своей лодке: " .. #out)
    return out
end

local function onStoreOwned(instance, ptable)
    storeOwned.logN = storeOwned.logN + 1
    local verbose = storeOwned.logN <= 3      -- подробный разбор первых трёх пересчётов
    if verbose then slog("пересчёт магазина #" .. storeOwned.logN .. ", включено: " .. tostring(storeOwned.ok and Settings.storeBoxes)) end
    if not storeOwned.ok or not Settings.storeBoxes then return end
    local ok, err = pcall(function()
        local owned = instance.OwnedItems
        if verbose then slog("OwnedItems: " .. tostring(owned) .. ", записей " .. tostring(safe(function() return owned.Count end))) end
        if owned == nil then return end
        local extra = {}   -- ident -> { prefab, n }
        for _, box in ipairs(storeBoxes(Timer.GetTime())) do
            if not box.Removed then
                local e = itemBoxExtra(box)
                if e ~= nil and e.count > 0 and e.ident ~= "" then
                    local x = extra[e.ident]
                    if x == nil then
                        x = { n = 0, prefab = safe(function() return ItemPrefab.Find(nil, e.ident) end) }
                        extra[e.ident] = x
                    end
                    x.n = x.n + e.count
                end
            end
        end
        local added = 0
        for ident, x in pairs(extra) do
            -- запись есть, если магазин торгует этим предметом и в ячейке лежит хоть один настоящий
            local has = x.prefab ~= nil and owned.ContainsKey(x.prefab)
            if verbose then slog("  " .. ident .. ": запас " .. x.n .. ", префаб " .. tostring(x.prefab ~= nil) .. ", в магазине " .. tostring(has)) end
            if has then
                owned[x.prefab].Add(x.n, true)
                added = added + x.n
            end
        end
        if verbose then slog("добавлено " .. added .. " шт") end
        if not storeOwned.reported then
            storeOwned.reported = true
            print("[StorageTerminal] магазин: к «на борту» добавлен запас ящиков Item IO, " .. added .. " шт")
        end
    end)
    if not ok then
        if storeOwned.logN <= 10 then slog("ОШИБКА: " .. tostring(err)) end
        if not storeOwned.reported then
            storeOwned.reported = true
            print("[StorageTerminal] магазин: не удалось добавить запас ящиков: " .. tostring(err))
        end
    end
end

local okStore, errStore = pcall(function()
    Hook.Patch("StorageTerminal.storeOwned", "Barotrauma.Store", "UpdateOwnedItems", onStoreOwned, Hook.HookMethodType.After)
end)
if not okStore then print("[StorageTerminal] счёт ящиков в магазине недоступен: " .. tostring(errStore)) end
slog("патч Store.UpdateOwnedItems: " .. (okStore and "ок" or ("ОШИБКА " .. tostring(errStore))))

-- Пометка изменённых хранилищ: игра кладёт/вынимает предмет - корневое хранилище «грязное».
-- Без новых локальных: главный блок файла упёрся в лимит Lua (200).
function cache.markDirty(inv)
    if inv == nil then return end
    local owner = safe(function() return inv.Owner end)
    if owner == nil or safe(function() return owner.OwnInventory end) == nil then return end   -- персонаж и т.п.
    local top, p, guard = owner, ownerItem(owner), 0
    while p ~= nil and guard < 16 do top, p, guard = p, ownerItem(p), guard + 1 end
    cache.dirty = cache.dirty or {}
    cache.dirty[top.ID] = true
end
cache.hookOk = pcall(function()
    Hook.Patch("StorageTerminal.dirtyPut", "Barotrauma.Inventory", "PutItem", function(instance, ptable)
        pcall(cache.markDirty, instance)
    end, Hook.HookMethodType.After)
    Hook.Patch("StorageTerminal.dirtyRemove", "Barotrauma.Inventory", "RemoveItem", function(instance, ptable)
        pcall(cache.markDirty, instance)
    end, Hook.HookMethodType.Before)
end)
if not cache.hookOk then print("[StorageTerminal] перехват перекладываний недоступен: пересборка целиком, как раньше") end

Hook.Add("think", "StorageTerminal.think", function()
    if ui.root == nil then return end
    local mode, held = heldMode()
    local now = Timer.GetTime()
    if mode ~= ui.mode or not sameItem(held, ui.held) then
        local wasTerminal = ui.mode == "terminal"
        ui.mode, ui.held = mode, held
        ui.minimap = (mode == "terminal") and hasComponent(held, "MiniMap") or nil
        if mode == "marker" then ui.markText.Text = labelText(held) end
        if mode == "terminal" then
            ui.lingerUntil = nil
        elseif wasTerminal and (ui.pick ~= nil or ui.target ~= nil) then
            -- убрал терминал: метки и подсветка ещё какое-то время видны
            if Settings.linger < 0 then ui.lingerUntil = -1
            elseif Settings.linger > 0 then ui.lingerUntil = now + Settings.linger
            else ui.lingerUntil = nil end
        end
        ui.lastRefresh = -100
    end
    if mode ~= "terminal" then
        if ui.lingerUntil ~= nil and ui.lingerUntil >= 0 and now >= ui.lingerUntil then
            ui.lingerUntil = nil
        end
        return
    end

    -- окно терминала отпустили после перетаскивания: запоминаем позицию
    if ui.termDrag ~= nil then
        local dragging = ui.termDrag.Dragging == true
        if ui.termWasDragging and not dragging then
            local off = ui.term.RectTransform.ScreenSpaceOffset
            Settings.termX, Settings.termY = off.X, off.Y
            saveSettings()
        end
        ui.termWasDragging = dragging
    end

    -- сканер: немного работы каждый кадр
    if scan ~= nil then
        local okS, eS = pcall(function()
            local t0 = ST.PERF.now()
            local ph = scan.phase
            if ph == "floor" or ph == "bots" then stepScanTail() else stepScan() end
            ST.PERF.note("скан:" .. ph, t0)
        end)
        if not okS then
            print("[StorageTerminal] scan error: " .. tostring(eS))
            scan = nil
        end
    else
        local cur = currentSub()
        local full = now - cache.lastItemScan >= ST.ITEM_RESCAN
            or (cache.sub ~= nil and cur ~= nil and cache.sub.ID ~= cur.ID)
        if full or now - cache.lastNodeScan >= ST.NODE_RESCAN then
            local okStart, eStart = pcall(startScan, full)
            if not okStart then
                -- не повторяем ошибку каждый кадр: следующая попытка по обычному таймеру
                cache.lastItemScan, cache.lastNodeScan = now, now
                scan = nil
                print("[StorageTerminal] scan start error: " .. tostring(eStart))
            end
        end
    end

    -- вид: раз в ST.VIEW_REFRESH, сразу после действий пользователя и после новой сборки данных
    if now - ui.lastRefresh >= ST.VIEW_REFRESH or ui.shownVersion ~= cache.version then
        ui.lastRefresh = now
        ui.shownVersion = cache.version
        local ok2, e2 = pcall(function()
            local t0 = ST.PERF.now()
            refresh()
            ST.PERF.note("вид:" .. tostring(ui.tab), t0)
        end)
        if not ok2 then print("[StorageTerminal] refresh error: " .. tostring(e2)) end
    end
end)

Hook.Patch("StorageTerminal.gui", "Barotrauma.GameScreen", "AddToGUIUpdateList", function()
    if ui.root == nil then return end
    -- слой мира: пока терминал в руке и пока метки «догорают» после него
    if overlayActive() then
        stretchToScreen(ui.worldRoot.RectTransform)
        ui.worldRoot.AddToGUIUpdateList(false, -1)   -- первым в очереди: под всеми окнами
    end
    if ui.mode == nil then return end
    stretchToScreen(ui.root.RectTransform)
    ui.term.Visible = ui.mode == "terminal"
    ui.mark.Visible = ui.mode == "marker"
    ui.mapPing.Visible = ui.mode == "terminal"
    ui.root.AddToGUIUpdateList()
end, Hook.HookMethodType.After)

Hook.Add("roundEnd", "StorageTerminal.roundEnd", function()
    ui.expanded = {}
    ui.selectedMarker = nil
    ui.target = nil
    ui.mode, ui.held, ui.minimap = nil, nil, nil
    ui.rows, ui.lastSig, ui.lastOrder = nil, nil, nil
    -- новый раунд: другая лодка/уровень, кэш собираем заново
    scan = nil
    cache.sub, cache.cands, cache.markerItems, cache.containers, cache.floor = nil, {}, {}, {}, {}
    cache.lastItemScan, cache.lastNodeScan = -100, -100
end)

print("[StorageTerminal] loaded" .. (MM_OK and "" or " (без мини-карты)"))
