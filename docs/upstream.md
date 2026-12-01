# Откуда это дерево

База: **этот репозиторий**, `origin/main` @ `eba7ae1` (2026-11-29).

2026-11-29 upstream вынес macOS из `luch-linux` сюда (`luch-linux` `7f4b046`): отправитель, приёмник и iOS теперь
в одном дереве (`luch-mac`). Прежняя база — `luch-linux@c3fbc4d`, каталог `macos/` — больше не существует.

- upstream: `ssh://forgejo@altlinux.space/Luch/luch-mac.git` (этот репозиторий)
- протокол: `luch-android/PROTOCOL.md` @ `org/main`, копия в `docs/PROTOCOL.md` (932 строки)

## Как обновлять

1. `git fetch origin` и взять нужную ветку этого репозитория; база — `origin/main`.
2. Прогнать `swift build --disable-sandbox`, `swift test --disable-sandbox` и `bylaws lint --skip-tests`.
3. Если рядом с пакетом есть checkout `luch-linux` (или задан `LUCH_LINUX`), тесты сверят с ним страницы и
   словари; без него эти тесты пропускаются.

## Что здесь наше, а не upstream

- `docs/superpowers/specs/`, `docs/superpowers/plans/` — спека и планы интеграции.
- `Bylaws.swift` — правила архитектурного линтера.
- `docs/PROTOCOL.md` — копия эталонного протокола.
- `Sources/LuchProto/Proto.swift` — добавлены наши `webPort` = 47801 и `caPort` = 47803 (47802 — TLS-порт
  приёмника, `PROTOCOL.md` 1a).
- `Sources/LuchProto/ControlProtocol.swift`, `Tools/gen-protocol.py`, `Tools/key-types.json`,
  `docs/PROTOCOL-TYPES.md` — типизированная модель протокола: 51 тип сообщения, ~310 полей.
- `Sources/LuchNet/AsyncControlChannel.swift`, `Sources/LuchNet/ControlLine.swift` — асинхронный канал на
  типизированных `Message`; синхронный `ControlChannel` и словарный `ControlMessage` удалены.
- `.github/workflows/tests.yml` — сборка, тесты и правила архитектуры на каждый push и pull request;
  `macos.yml` — сборка, подпись и нотаризация приложения.

## Где наш прежний код

- тег `pre-integration-2026-11-28` и ветка `ios` — полное дерево до импорта;
- архив рабочего дерева: `.tmp/standalone-sources-pre-integration.tar.gz` (в рабочем каталоге сессии).

## Baseline (2026-11-28)

- Окружение: Xcode 27.2, Swift 6.4.2, opus 1.6.1 (brew), macOS 27.2.1 arm64.
- `swift build --disable-sandbox`: `Build complete! (8,95 с)`.
- `swift build --build-tests --disable-sandbox`: `Build complete! (10,10 с)`.
- `swift test --disable-sandbox`: **305 тестов, 2 пропущено, 1 падение** (0 unexpected), ~730 с.
  - Падение: `PairingFlowTests.testReportsAreKeptAndTaken` — таймаут ожидания 5 с под нагрузкой полного прогона; изолированно весь `PairingFlowTests` даёт 9/9 зелёных. Известный флейк, не блокирует интеграцию.
- Тестам тогда нужны были соседние каталоги `luchd/` и `gnome-extension/` (симлинки на `luch-linux`); без них падали 5 тестов, сверяющих наши страницы с файлами `luchd`/`gnome-extension`. Теперь такие тесты пропускаются.

Логи прогонов: `.superpowers/sdd/2026-11-28-integration-phase-0-1/test-baseline*.log` (git-ignored).

## Дымовая сборка `.app` (2026-11-28)

- `./Tools/make-app.sh` → `.build/Luch.app`, подпись ad-hoc, `Identifier=dev.luch.mac`.
- Внутри бандла: `LuchApp`, `luchctl`, `Frameworks/libLuchNowPlaying.dylib`, `Frameworks/libopus.0.dylib`.

## Соседние репозитории (2026-11-30)

- `assets/AppIcon.icns` в репозитории: `Tools/make-app.sh` собирает бандл без `luch-linux` рядом.
- Тесты, сверяющие страницы и словари с `luchd`/`gnome-extension`, берут checkout `luch-linux` из `LUCH_LINUX` или
  рядом с пакетом; без него они пропускаются (`XCTSkip`), а не падают.

## Известный флейк (принят 2026-11-28)

`PairingFlowTests.testReportsAreKeptAndTaken` падает примерно в трети прогонов: ждёт уведомление о новом отчёте по TLS не дольше 5 с и на загруженной машине не успевает. Изолированно: 2 прохода из 3. Наши правки фаз 0–1 к этому пути не относятся (тест не использует `Proto.caPort`/`webPort`), флейк виден уже в первых baseline-логах. Решение владельца: принять как известное поведение upstream и не чинить здесь. На прогоне 2026-11-30 тест зелёный.


## Тесты и правила (2026-11-30)

- `swift build --disable-sandbox`: `Build complete!`; предупреждения — в основном main-actor изоляция в `LuchApp`
  (плюс старые: deprecated `init(cString:)`, `var` вместо `let`).
- `swift test --disable-sandbox`: **371 тест, 2 пропущено, 0 падений**.
- `bylaws lint --skip-tests`: **0 нарушений**.
- В CI это гоняет `.github/workflows/tests.yml` (сборка, `swift test`, правила — отдельным job).

## Swift 6 (2026-11-29)

- Пакет: `swift-tools-version:6.0`; все таргеты в режиме Swift 6.
- Приёмник (`LuchReceive`, `LuchAudio`, `LuchReceiveUI`, `LuchViewer`) был на v6 у upstream; остальные таргеты
  пакета (всего их 25, включая `LuchApp`, `LuchCrash` и тесты) переведены на v6 нами.
- Исключения: `nonisolated(unsafe)` для глобалов, чей доступ защищён замком или происходит только на main;
  `@unchecked Sendable` для AppKit-объектов и типов, чьё состояние под замком.
- `LuchApp` остаётся nonisolated (без `defaultIsolation(MainActor)`): UI вызывается с main, сеть и звук — нет.
  Это даёт предупреждения о main-actor изоляции, но не ошибок; поведение не менялось.
