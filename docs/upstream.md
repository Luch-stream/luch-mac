# Откуда это дерево

База: **этот репозиторий**, `origin/main` @ `eba7ae1` (2026-11-29).

2026-11-29 upstream вынес macOS из `luch-linux` сюда (`luch-linux` `7f4b046`): отправитель, приёмник и iOS теперь
в одном дереве (`luch-mac`). Прежняя база — `luch-linux@c3fbc4d`, каталог `macos/` — больше не существует.

- upstream: `ssh://forgejo@altlinux.space/Luch/luch-linux.git` (и GitHub `Luch-stream/luch-linux`)
- протокол: `luch-android/PROTOCOL.md` @ `org/main`, копия в `docs/PROTOCOL.md` (932 строки)

## Как обновлять

1. `git -C ../luch-linux pull` (или fetch нужной ветки).
2. Повторить импорт по шагам плана фазы 0 (`rsync` по `Sources/Tests/Tools` + `Package.swift` + `README.md`).
3. Прогнать `swift build --disable-sandbox` и `swift test --disable-sandbox`.

## Что здесь наше, а не upstream

- `docs/superpowers/specs/`, `docs/superpowers/plans/` — спека и планы интеграции.
- `Bylaws.swift` — правила архитектурного линтера.
- `docs/PROTOCOL.md` — копия эталонного протокола.
- `Sources/LuchProto/Proto.swift` — добавлены наши `webPort` (47801) и `caPort` (47802).
- (фаза 3) `Sources/LuchReceive`, `Sources/LuchAudio`, `Sources/LuchViewer` — возвращаются из тега `pre-integration-2026-11-28`.

## Где наш прежний код

- тег `pre-integration-2026-11-28` и ветка `ios` — полное дерево до импорта;
- архив рабочего дерева: `.tmp/standalone-sources-pre-integration.tar.gz` (в рабочем каталоге сессии).

## Baseline (2026-11-28)

- Окружение: Xcode 27.2, Swift 6.4.2, opus 1.6.1 (brew), macOS 27.2.1 arm64.
- `swift build --disable-sandbox`: `Build complete! (8,95 с)`.
- `swift build --build-tests --disable-sandbox`: `Build complete! (10,10 с)`.
- `swift test --disable-sandbox`: **305 тестов, 2 пропущено, 1 падение** (0 unexpected), ~730 с.
  - Падение: `PairingFlowTests.testReportsAreKeptAndTaken` — таймаут ожидания 5 с под нагрузкой полного прогона; изолированно весь `PairingFlowTests` даёт 9/9 зелёных. Известный флейк, не блокирует интеграцию.
- Тестам нужны соседние каталоги: `luchd/` и `gnome-extension/` рядом с пакетом (симлинки на `luch-linux/luchd` и `luch-linux/gnome-extension`). Без них дополнительно падают 5 тестов, которые сверяют наши страницы с файлами `luchd`/`gnome-extension`.

Логи прогонов: `.superpowers/sdd/2026-11-28-integration-phase-0-1/test-baseline*.log` (git-ignored).

## Дымовая сборка `.app` (2026-11-28)

- `./Tools/make-app.sh` → `.build/Luch.app`, подпись ad-hoc, `Identifier=dev.luch.mac`.
- Внутри бандла: `LuchApp`, `luchctl`, `Frameworks/libLuchNowPlaying.dylib`, `Frameworks/libopus.0.dylib`.
- Для сборки бандла нужен `assets/AppIcon.icns` рядом с пакетом (симлинк на `luch-linux/assets`). Воспроизводимость без соседних репозиториев — задача фазы 5 (вендоринг ассетов или путь в `Tools/`).

## Известные пробелы (на 2026-11-28)

- Тесты и сборка бандла рассчитывают на соседние каталоги: `luchd/`, `gnome-extension/`, `assets/` (симлинки на `luch-linux`). Отдельный клон `standalone` без `luch-linux` рядом соберётся, но 5 тестов и `make-app.sh` упадут.

## Известный флейк (принят 2026-11-28)

`PairingFlowTests.testReportsAreKeptAndTaken` падает примерно в трети прогонов: ждёт уведомление о новом отчёте по TLS не дольше 5 с и на загруженной машине не успевает. Изолированно: 2 прохода из 3. Наши правки фаз 0–1 к этому пути не относятся (тест не использует `Proto.caPort`/`webPort`), флейк виден уже в первых baseline-логах. Решение владельца: принять как известное поведение upstream и не чинить здесь — код этого пути всё равно переписывается в фазе 2 (Swift 6).


## Swift 6 (2026-11-29)

- Пакет: `swift-tools-version:6.0`; все таргеты в режиме Swift 6.
- Приёмник (`LuchReceive`, `LuchAudio`, `LuchReceiveUI`, `LuchViewer`) был на v6 у upstream; отправитель
  (остальные 20 таргетов, включая `LuchApp`, `LuchCrash` и тесты) переведён на v6 нами.
- Исключения, все с комментарием в коде: `nonisolated(unsafe)` для глобалов, чей доступ защищён замком или
  происходит только на main; `@unchecked Sendable` для AppKit-объектов и типов, чьё состояние под замком.
- `LuchApp` остаётся nonisolated (без `defaultIsolation(MainActor)`): UI вызывается с main, сеть и звук — нет.
  Это даёт предупреждения о main-actor изоляции, но не ошибок; поведение не менялось.
