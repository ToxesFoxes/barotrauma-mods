-- Загрузчик Free Item Windows: пишет журнал ещё до основного кода и ловит любые его ошибки,
-- включая ошибки компиляции (LuaCs их не показывает). Основной код - Lua/freeitemwindows_impl.lua.
if SERVER then return end
local MOD_PATH = ...
FIW_MOD_PATH = MOD_PATH
local LOG = MOD_PATH and (tostring(MOD_PATH) .. "/freeitemwindows.log") or nil
local function boot(msg)
    print("[FreeItemWindows] " .. msg)
    if LOG then pcall(function() File.Write(LOG, msg .. "\n") end) end
end
boot("загрузчик: путь " .. tostring(MOD_PATH))
local ok, err = pcall(function() dofile(tostring(MOD_PATH) .. "/Lua/freeitemwindows_impl.lua") end)
if not ok then
    boot("ОШИБКА основного кода: " .. tostring(err))
end
