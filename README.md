# barotrauma-mods

[![Build](https://github.com/ToxesFoxes/barotrauma-mods/actions/workflows/build.yml/badge.svg)](https://github.com/ToxesFoxes/barotrauma-mods/actions/workflows/build.yml)
[![Release](https://img.shields.io/github/v/release/ToxesFoxes/barotrauma-mods)](https://github.com/ToxesFoxes/barotrauma-mods/releases/latest)

**Barotrauma mods** for game version 1.15 (Home & Harbor), Windows client: C# plugins for the game's built-in
LuaCs / plugin system (Harmony patches) and Lua mods.
**UltrawideMenuFix** — ultrawide / 21:9 / 32:9 support for the main menu (3440×1440 and wider) with draggable menu panels;
**CrewLimitFix** — removes the 16 crew members hire limit; **StoreCompact** — compact store (shop) rows;
**UIDevTools** — in-game UI inspector and a Figma-like browser UI editor for modders;
**StorageTerminal** — storage terminal: search every container on the submarine, inventory overview, lists, item
transfer by bot crew; **FreeItemWindows** — move item / container windows anywhere on screen;
**SmarterBotAIFix** — Smarter Bot AI fix for the LuaCs sandbox.
Ready-to-install zips for `LocalMods` are on the [Releases](https://github.com/ToxesFoxes/barotrauma-mods/releases) page.
Documentation below is in Russian.

---

Мои моды для [Barotrauma](https://barotraumagame.com/) (проверено на 1.15.34.1, клиент Windows).
C#-плагины для встроенного в игру LuaCs, Lua-моды и пара утилит для сейвов.

## Моды

### C#-плагины (`plugins/`)

| Мод | Что делает | Настройки (рядом с DLL) |
|---|---|---|
| [**UltrawideMenuFix**](plugins/UltrawideMenuFix/README.md) | На экранах шире 2.3:1 (например, 3440×1440) растягивает главное меню на весь экран вместо рамки 16:9, прижатой влево. Панели главного меню можно перетаскивать; двойной клик возвращает панель на место. Также растягивает итоги раунда и окно аванпоста DLC Home & Harbor. | `positions.txt` — позиции панелей |
| [**CrewLimitFix**](plugins/CrewLimitFix/README.md) | Снимает лимит экипажа 16 в окне найма (патч IL: константа 16 в `HRManagerUI` меняется на свой лимит). Сейв не меняется. *В игре ещё не проверен.* | `max.txt` — новый лимит (по умолчанию 64) |
| [**StoreCompact**](plugins/StoreCompact/README.md) | Компактные строки в окне магазина: ниже строка, шире колонка названия, мельче подписи, шире панели. | `settings.txt` — `rowheight`, `nameshare`, `smalltext`, `nametext`, `panelwidth`, `categoryscale` |
| [**UIDevTools**](plugins/UIDevTools/README.md) | Инспектор интерфейса игры, как DevTools в браузере. По F12 — панель в игре: подсветка и выбор элементов, дерево, правка `RectTransform`, текста, цветов и шрифтов на лету. На `http://127.0.0.1:7878` — браузерный редактор в стиле Figma: холст с живой картинкой игры, слои, перетаскивание и изменение размера, отступы и flex-раскладка, режим управления игрой, добавление элементов, Undo/Redo. Правки экспортируются в JSON с готовым C# для патчей и могут применяться при каждом построении экрана (пользовательские стили). Подробнее — [plugins/UIDevTools/README.md](plugins/UIDevTools/README.md). | `edits.json` — правки, добавленные элементы, флаг автоприменения |

Каждый плагин — клиентский (`targets="Client"`), в мультиплеере не синхронизируется.

[![UIDevTools: браузерный редактор интерфейса игры](plugins/UIDevTools/screenshot.png)](plugins/UIDevTools/README.md)

[![StoreCompact: компактное окно магазина](plugins/StoreCompact/screenshot.webp)](plugins/StoreCompact/README.md)

### Lua-моды (`lua/`)

| Мод | Что делает |
|---|---|
| [**StorageTerminal**](lua/StorageTerminal/README.md) (Складской терминал) | Предмет-терминал: дерево всех хранилищ подлодки по отсекам и «на полу», поиск с подсветкой на мини-карте и в мире, сводка, свои списки с ценами и нужным количеством, перенос предметов ботами экипажа. Плюс таблички-метки зон. План развития — [docs/StorageTerminal-PLAN.md](docs/StorageTerminal-PLAN.md). |
| [**FreeItemWindows**](lua/FreeItemWindows/README.md) | Окна предметов (шкафы, фабрикатор, разборщик, сонар…) можно положить куда угодно на экране, а не только в узкой зоне HUD; запрещено лишь перекрывать другое окно больше чем наполовину. Позиции запоминаются. |
| [**SmarterBotAIFix**](lua/SmarterBotAIFix/README.md) | Прокладка для мода Smarter Bot AI под песочницу нового LuaCs: подменяет недоступные `XElement.Load` и `ToolBox.CleanUpPath`. **В списке модов должен стоять выше Smarter Bot AI.** |

[![Складской терминал: дерево хранилищ подлодки по отсекам](lua/StorageTerminal/screenshot.webp)](lua/StorageTerminal/README.md)

Пользовательские данные Lua-модов в репозиторий не попадают — вместо них лежат примеры `*.example.txt`
(`lists`, `presets`, `settings` у терминала, `sonar_positions` у FreeItemWindows). Моды пишут эти файлы сами, когда меняются настройки;
пример можно скопировать без суффикса `.example`, чтобы начать с готовых значений.

### Утилиты (`scripts/`)

Python 3, без зависимостей. Запускать при закрытой игре.

- `uncheat.py <сейв>` — снимает флаг читов в сейве (`cheatsenabled="true"` → `"false"`).
- `savediff.py <сейв1> <сейв2>` — сравнивает, где лежали предметы до и после (только чтение).

## Установка

Папка мода копируется в `<игра>\LocalMods\<ИмяМода>` и включается в меню «Моды».

Проще всего взять готовый архив со страницы [Releases](https://github.com/ToxesFoxes/barotrauma-mods/releases):
в каждом zip одна папка мода — распаковать её в `LocalMods`. При обновлении не затирайте свои файлы настроек `*.txt`.

- **Lua-моды** — скопировать папку из `lua/` целиком. Нужен встроенный в игру LuaCs (есть начиная с 1.15).
- **C#-плагины** — собрать (см. ниже): сборка сама кладёт мод в `LocalMods`. Либо вручную положить в
  `LocalMods\<ИмяМода>` собранную DLL и всё из папки `mod/` плагина.
  C#-моды запускаются только с разрешения: когда игра спросит про запуск C#-кода модов, его нужно дать.

## Сборка C#-плагинов

Нужен .NET SDK 8 или новее и установленная игра (сборка ссылается на её `Barotrauma.dll`, `0Harmony.dll` и т.д.).

```powershell
dotnet build -c Release
```

Путь к игре задаётся свойством `BaroDir` в общем [Directory.Build.props](Directory.Build.props)
(по умолчанию `F:\Games\steamapps\common\Barotrauma`). Если игра в другом месте:

- разово: `dotnet build -c Release -p:BaroDir="D:\SteamLibrary\steamapps\common\Barotrauma"`;
- постоянно: создать `Directory.Build.local.props` рядом с `Directory.Build.props` (он в `.gitignore`):

  ```xml
  <Project>
    <PropertyGroup>
      <BaroDir>D:\SteamLibrary\steamapps\common\Barotrauma</BaroDir>
    </PropertyGroup>
  </Project>
  ```

После сборки [Directory.Build.targets](Directory.Build.targets) копирует в `$(BaroDir)\LocalMods\<Проект>`
DLL и файлы из `mod/` (`filelist.xml`, `PluginInfo.xml`). Файлы настроек (`*.txt`) копируются только если
их там ещё нет — свои значения не затираются. Отключить копирование: `-p:NoDeploy=true`;
другая папка: `-p:ModDir=...`. При запущенной игре DLL занята — закройте игру перед сборкой.

Упаковать все моды в zip, как в релизе: `dotnet build -c Release -p:NoDeploy=true`, затем
`powershell -File scripts/package.ps1` → `dist/<Мод>.zip` (в архив попадают только файлы под git).

## Автосборка и релизы

[.github/workflows/build.yml](.github/workflows/build.yml) на каждый push в `main` и pull request собирает плагины
и выкладывает zip всех модов артефактом сборки. DLL игры в репозитории нет: CI собирает `Barotrauma.dll` и
остальные сборки из открытых исходников игры ([FakeFishGames/Barotrauma](https://github.com/FakeFishGames/Barotrauma))
на коммите нужной версии и кэширует их. Версия задана в начале workflow (`BAROTRAUMA_VERSION`, `BAROTRAUMA_COMMIT`) —
после обновления игры поменять обе строки.

Релиз: тег `v*` (например, `git tag v1.0.0 && git push origin v1.0.0`) — workflow собирает моды и публикует
GitHub Release с zip каждого мода.

## Структура

```
plugins/<Мод>/          C#-плагин: .csproj, Plugin.cs, mod/ (файлы мода, кроме DLL)
lua/<Мод>/              Lua-мод в том виде, как лежит в LocalMods
scripts/                утилиты для сейвов, package.ps1 — упаковка модов в zip
.github/workflows/      автосборка и релизы
docs/                   заметки и планы
Directory.Build.props   общий путь к игре (BaroDir)
Directory.Build.targets копирование собранного мода в LocalMods
```
