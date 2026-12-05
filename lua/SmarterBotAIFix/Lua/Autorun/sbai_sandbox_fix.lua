-- Smarter Bot AI (sandbox fix)
--
-- Новый LuaCs (1.0.121) запускает Lua-моды в песочнице: у XElement спрятан Load (чтение файла
-- в обход проверок), ToolBox может быть недоступен. Smarter Bot AI в Shared/constants.lua читает
-- свою версию так:
--     XElement.Load(ToolBox.CleanUpPath(path .. "/filelist.xml")).GetAttributeString("modversion", "0.0.0")
-- и падает, из-за чего файл констант обрывается на середине и мод не запускается.
--
-- Здесь подменяем только недоступные части: XElement.Load читает файл через разрешённый File.Read
-- и отдаёт атрибуты корневого элемента; всё остальное у XElement/ToolBox остаётся родным.
-- ВАЖНО: этот мод должен стоять в списке модов ВЫШЕ Smarter Bot AI.

local TAG = "[SBAI sandbox fix]"

local function accessible(f)
    local ok, v = pcall(f)
    return ok and v ~= nil
end

local function cleanUpPath(p)
    p = tostring(p or ""):gsub("\\", "/"):gsub("/+", "/")
    return p
end

-- ToolBox.CleanUpPath
if not accessible(function() return ToolBox.CleanUpPath end) then
    local orig = ToolBox
    ToolBox = setmetatable({ CleanUpPath = cleanUpPath }, {
        __index = function(_, k)
            if orig == nil then return nil end
            local ok, v = pcall(function() return orig[k] end)
            if ok then return v end
            return nil
        end,
    })
    print(TAG .. " ToolBox.CleanUpPath подменён")
end

-- XElement.Load: только корневой элемент и его атрибуты (этого хватает SBAI)
local function rootAttributes(text)
    local body = text:gsub("<%?.-%?>", ""):gsub("<!%-%-.-%-%->", "")
    local name, attrs = body:match("<([%a_][%w_:%.%-]*)([^>]*)>")
    local map = {}
    if attrs then
        for k, v in attrs:gmatch("([%a_][%w_:%.%-]*)%s*=%s*\"([^\"]*)\"") do
            map[string.lower(k)] = v
        end
    end
    return name, map
end

local function fakeElement(path)
    local ok, text = pcall(function() return File.Read(path) end)
    if not ok or text == nil then
        error(TAG .. " не удалось прочитать " .. tostring(path) .. ": " .. tostring(text))
    end
    local name, attrs = rootAttributes(text)
    local el = { Name = name }
    -- SBAI вызывает через точку: el.GetAttributeString("modversion", "0.0.0")
    el.GetAttributeString = function(key, def)
        local v = attrs[string.lower(tostring(key))]
        if v == nil then return def end
        return v
    end
    el.GetAttribute = el.GetAttributeString
    return el
end

if not accessible(function() return XElement.Load end) then
    local orig = XElement
    XElement = setmetatable({ Load = fakeElement }, {
        __index = function(_, k)
            if orig == nil then return nil end
            local ok, v = pcall(function() return orig[k] end)
            if ok then return v end
            return nil
        end,
    })
    print(TAG .. " XElement.Load подменён (чтение через File.Read)")
end
