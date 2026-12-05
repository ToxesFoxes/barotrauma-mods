# Smarter Bot AI (sandbox fix)

Lua-прокладка, которая позволяет запустить мод [Smarter Bot AI](https://steamcommunity.com/sharedfiles/filedetails/?id=3343911734)
(Steam Workshop 3343911734) со встроенным в игру LuaCs. Сам Smarter Bot AI не меняется и в этот мод не входит.

## Что делает

Встроенный LuaCs запускает Lua-моды в песочнице: у `XElement` спрятан `Load` (чтение файла в обход проверок),
`ToolBox` может быть недоступен. Smarter Bot AI в `Shared/constants.lua` читает свою версию так:

```lua
XElement.Load(ToolBox.CleanUpPath(path .. "/filelist.xml")).GetAttributeString("modversion", "0.0.0")
```

и падает. Файл констант обрывается на середине, и мод не запускается.

Прокладка подменяет только недоступные части:

- `ToolBox.CleanUpPath` — своя версия: обратные слэши в прямые, двойные слэши в одинарные;
- `XElement.Load` — читает файл через разрешённый `File.Read` и отдаёт корневой элемент с его атрибутами
  (`GetAttributeString`, `GetAttribute`). Этого хватает Smarter Bot AI.

Всё остальное у `XElement` и `ToolBox` остаётся родным. Если `XElement.Load` и `ToolBox.CleanUpPath` в песочнице
доступны, прокладка ничего не подменяет. Что подменено, видно в консоли по префиксу `[SBAI sandbox fix]`.

## Установка

1. Подпишитесь на Smarter Bot AI в Мастерской Steam.
2. Готовый архив — на странице [Releases](https://github.com/ToxesFoxes/barotrauma-mods/releases), или скопируйте
   папку `lua/SmarterBotAIFix` из репозитория. Положите папку `SmarterBotAIFix` в `<игра>\LocalMods\`.
3. В меню «Моды» включите оба мода. **SmarterBotAIFix должен стоять в списке выше Smarter Bot AI**, иначе он
   загрузится позже и не успеет подменить функции.

## Настройки

Нет.

## Совместимость

- Barotrauma 1.15.34.1 со встроенным LuaCs. Прокладка написана под Smarter Bot AI 1.7.2a; с другими версиями
  не проверялась.
- Подмена глобальная: `XElement` и `ToolBox` подменяются для всех Lua-модов, которые загружаются после прокладки.

## Ограничения

- Подменённый `XElement.Load` умеет только корневой элемент и его атрибуты: ни дочерних элементов, ни текста.
  Другой мод, которому нужен полный XML через `XElement.Load`, с прокладкой работать не будет.
- Прокладка чинит только запуск Smarter Bot AI. Если в нём есть другие места, которые песочница не пускает,
  они не исправлены.
