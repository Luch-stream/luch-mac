# Интеграция upstream macOS — фазы 0–1 (vendor import + протокол)

> **Для агентов-исполнителей:** ОБЯЗАТЕЛЬНЫЙ СКИЛЛ: `superpowers:subagent-driven-development` (рекомендуется) или `superpowers:executing-plans` — реализуй этот план задача за задачей. Шаги отмечены чекбоксами (`- [ ]`).

## Статус (2026-11-30)

План писался 28 ноября под базу `luch-linux/macos@c3fbc4d`. 29 ноября upstream вынес macOS в `luch-mac`
(`luch-linux@7f4b046`), и работа переехала на `origin/main` этого репозитория (`eba7ae1`): приёмник там уже
лежит в дереве.

- Задачи 1–4 выполнены в прежней базе и перенесены на `luch-mac`; `docs/upstream.md` описывает новую базу,
  `docs/PROTOCOL.md` на месте.
- Задача 5 (порты) — сделана; `caPort` = **47803**, потому что 47802 — TLS-порт приёмника (`PROTOCOL.md` 1a).
- Задача 6 (правила) — сделана: `Bylaws.swift` описывает 7 слоёв, `bylaws lint --skip-tests` даёт 0 нарушений.
- Задача 7 (дымовая сборка `.app`) — сделана 28 ноября; теперь приложение собирает `macos.yml`.
- Задача 8 (мёртвая копия `Luch`) — каталога нет.
- **Фаза 3 отменена**: возвращать приёмник из тега не нужно, `LuchReceive`, `LuchAudio`, `LuchReceiveUI` и
  `LuchViewer` уже в `origin/main` этого репозитория.

Осталось из этого плана: ничего. Задачи ниже оставлены как история работ; всё, что в них сказано про
swift-tools 5.9, базу `c3fbc4d` и возврат приёмника на фазе 3, — состояние на 28 ноября.

**Цель:** получить в `standalone` дерево upstream-macOS как базу интеграции, с зафиксированным происхождением и работающей сборкой, и вернуть на место наши веб-порты в общем `LuchProto`.

**Архитектура:** upstream заменяет наши `Sources/Tests/Tools/Package.swift` целиком; наш код остаётся в git (ветка `ios`, тег `pre-integration-2026-11-28`). Приёмник возвращать не пришлось: upstream влил его в `luch-mac` вместе с отправителем. Протокол единый — `PROTOCOL.md` (932 строки), копия лежит в репозитории.

**Стек:** Swift 6.4.2 / Xcode 27.2, SwiftPM (swift-tools 5.9 в базе), AppKit, VideoToolbox, ScreenCaptureKit, opus (brew), `bylaws` 0.7.0.

**Спека:** `docs/superpowers/specs/2026-11-28-luch-mac-integration-design.md`. Отчёт по объёму: `docs/luch-mac-full-integration-report.md` (в рабочем каталоге сессии).

## Global Constraints

- Лицензия GPL-3.0: SPDX-заголовки не удалять и не добавлять чужим файлам свои.
- База — ровно `luch-linux@c3fbc4d`, каталог `macos/`; SHA фиксируется в commit message и в `docs/upstream.md`.
- Протокол — только `luch-android/PROTOCOL.md` (932 строки, `org/main`); вторая спека не создаётся.
- Порты: `47800` — контроль/mDNS (существует у них), `47801` — HTTPS-страница веб-приёмника, `47803` — выдача CA (наши); `47802` — TLS-порт приёмника (`PROTOCOL.md` 1a).
- Фазы 0–1 остаются на swift-tools 5.9: Swift 6 — отдельный план (фаза 2).
- Сборка в этой среде: `swift build --disable-sandbox` (SwiftPM запускает `sandbox-exec`, которого внутри песочницы нет).
- Совместимость на проводе не поддерживается (решение зафиксировано в спеке §4).

## Review Focus

Это то, что спека подразумевает, но тесты фаз 0–1 не покрывают. Каждый пункт привязан к задаче, которая его ловит, или явно оставлен на ручную проверку.

1. **Пропажа нашего кода при импорте** — если `rsync --delete` заденет `docs/` или `Bylaws.swift`, мы потеряем спеку и правила. Ловится шагом проверки после импорта в Задаче 2.
2. **Тихая потеря `LuchReceive`/`LuchAudio`/`LuchViewer`** — на 28 ноября они удалялись из рабочего дерева и нужны были на фазе 3; доступность проверялась из тега (Задача 2, шаг 4). Фаза 3 отменена: приёмник уже в `origin/main`.
3. **Тесты upstream требуют сети/устройств** — их 48 файлов могут частично падать офлайн; это фиксируется как baseline, а не «чинится» в фазе 0 (Задача 4).
4. **Сборка без `--disable-sandbox`** — в этой среде падает с `sandbox_apply: Operation not permitted`; команда без флага выглядит как поломка дерева (Задача 1, Задача 4).
5. **Отсутствие `opus` в brew** — `COpus` не соберётся, и ошибка будет выглядеть как проблема SwiftPM (Задача 4, шаг 1 проверяет `brew list opus`).

---

### Задача 1: Сохранить текущее дерево и отпочковаться

**Files:** нет изменений файлов; операции git.

**Interfaces:**
- Consumes: `ios@21b8c8d` (спека интеграции закоммичена).
- Produces: тег `pre-integration-2026-11-28` и ветка `integration/protocol-v1`, из которой работают все следующие задачи.

- [ ] **Шаг 1: Проверить, что дерево чистое**

Run: `cd luch-mac/standalone && git status --short`
Expected: пусто.

- [ ] **Шаг 2: Поставить тег на текущее состояние**

Run: `git tag pre-integration-2026-11-28 && git tag -l 'pre-integration*'`
Expected: `pre-integration-2026-11-28`.

- [ ] **Шаг 3: Создать рабочую ветку**

Run: `git checkout -b integration/protocol-v1 && git rev-parse --abbrev-ref HEAD`
Expected: `integration/protocol-v1`.

- [ ] **Шаг 4: Зафиксировать точку отсчёта**

Run: `git log --oneline -1`
Expected: `21b8c8d Docs: the integration design spec — upstream macOS as the base, our receiver and settings on top`.

---

### Задача 2: Vendor import дерева upstream

**Files:**
- Modify: `Package.swift` (заменить на upstream)
- Replace: `Sources/**`, `Tests/**`, `Tools/**`
- Delete (из рабочего дерева, не из истории): `Sources/LuchReceive/**`, `Sources/LuchAudio/**`, `Sources/LuchViewer/**`, `Sources/LuchWeb/**`, `Sources/LuchEngine/**`, `Sources/LuchMedia/**`, `Sources/LuchNet/**`, `Sources/LuchProto/**`, `Sources/LuchLocal/**`, `Sources/luch/**`, `Sources/LuchApp/**`, `Sources/luchctl/**`, `Sources/COpus/**`

**Interfaces:**
- Consumes: `../luch-linux/macos` (соседний checkout, HEAD `c3fbc4d`).
- Produces: пакет `Luch` с 17 таргетами upstream; наш код доступен как `git show pre-integration-2026-11-28:<path>`.

- [ ] **Шаг 1: Подтвердить у владельца, что шаг удаляет наши Sources из рабочего дерева**

Спросить явно: «Задача 2 удаляет наши `Sources/` из рабочего дерева (история в теге `pre-integration-2026-11-28`). Разрешить?» Дождаться «да» в текущем ходе.

- [ ] **Шаг 2: Убедиться, что upstream на нужном коммите**

Run: `git -C ../luch-linux rev-parse --short HEAD`
Expected: `c3fbc4d`.

- [ ] **Шаг 3: Заменить каталоги источников, тестов и инструментов**

Run:
```bash
rsync -a --delete --exclude '.build' ../luch-linux/macos/Sources/ Sources/
rsync -a --delete ../luch-linux/macos/Tests/ Tests/
rsync -a --delete ../luch-linux/macos/Tools/ Tools/
cp ../luch-linux/macos/Package.swift Package.swift
cp ../luch-linux/macos/README.md README.md
```
Expected: без ошибок; `ls Sources | wc -l` → 17.

- [ ] **Шаг 4: Проверить, что наш приёмник восстановим из тега**

Run: `git show pre-integration-2026-11-28:Sources/LuchReceive/Receiver.swift | head -2`
Expected: строка `// The macOS receiver: announces itself as `_luch._tcp`, speaks the JSON control channel…`.

- [ ] **Шаг 5: Проверить, что спека и правила не задеты**

Run: `ls docs/superpowers/specs/ Bylaws.swift`
Expected: файл спеки на месте и `Bylaws.swift` на месте.

- [ ] **Шаг 6: Закоммитить импорт**

Run:
```bash
git add -A
git commit -m "Import the upstream macOS tree (luch-linux@c3fbc4d) as the base of the integration"
git show --stat HEAD | tail -3
```
Expected: коммит создан, в статистике порядка 150 файлов.

---

### Задача 3: Зафиксировать происхождение и положить PROTOCOL.md

**Files:**
- Create: `docs/upstream.md`
- Create: `docs/PROTOCOL.md`

**Interfaces:**
- Consumes: `luch-android@org/main` (эталонный `PROTOCOL.md`).
- Produces: `docs/PROTOCOL.md` — 932 строки, на него ссылаются спека §4 и все следующие фазы.

- [ ] **Шаг 1: Скопировать эталонный протокол из upstream-ветки**

Run: `git -C ../luch-android show org/main:PROTOCOL.md > docs/PROTOCOL.md && wc -l docs/PROTOCOL.md`
Expected: `932 docs/PROTOCOL.md`.

- [ ] **Шаг 2: Записать происхождение**

Создать `docs/upstream.md` с содержимым:

```markdown
# Откуда это дерево

База: `luch-linux` @ `c3fbc4d`, каталог `macos/`, импортировано 2026-11-28.

- upstream: `ssh://forgejo@altlinux.space/Luch/luch-linux.git` (и GitHub `Luch-stream/luch-linux`)
- протокол: `luch-android/PROTOCOL.md` @ `org/main`, копия в `docs/PROTOCOL.md` (932 строки)

## Как обновлять

1. `git -C ../luch-linux pull` (или fetch нужной ветки).
2. Повторить импорт по шагам плана фазы 0 (`rsync` по `Sources/Tests/Tools` + `Package.swift`).
3. Прогнать `swift build --disable-sandbox` и `swift test --disable-sandbox`.

## Что здесь наше, а не upstream

- `docs/superpowers/specs/`, `docs/superpowers/plans/` — планы интеграции.
- `Bylaws.swift` — правила архитектурного линтера.
- `docs/PROTOCOL.md` — копия эталонного протокола.
- (фаза 3) `Sources/LuchReceive`, `Sources/LuchAudio`, `Sources/LuchViewer`.
```

- [ ] **Шаг 3: Закоммитить**

Run: `git add docs/upstream.md docs/PROTOCOL.md && git commit -m "Docs: record the upstream provenance and pin PROTOCOL.md"`

---

### Задача 4: Baseline-сборка и тесты

**Files:**
- Modify: `docs/upstream.md` (раздел «Baseline»)

**Interfaces:**
- Consumes: пакет после Задачи 2.
- Produces: зафиксированный baseline в `docs/upstream.md` — на него ссылаются фазы 2–5.

- [ ] **Шаг 1: Проверить зависимость opus и собрать**

Run: `brew list --versions opus && swift build --disable-sandbox 2>&1 | tail -3`
Expected: версия opus и `Build complete!` (порядка 8–30 с).

- [ ] **Шаг 2: Собрать тестовый таргет**

Run: `swift build --build-tests --disable-sandbox 2>&1 | tail -3`
Expected: `Build complete!`.

- [ ] **Шаг 3: Прогнать тесты и записать результат**

Run: `swift test --disable-sandbox 2>&1 | tail -6`
Expected: строка вида `Executed N tests, with M failures`. **M ≠ 0 не блокирует фазу 0** — результат фиксируется как есть.

- [ ] **Шаг 4: Записать baseline в `docs/upstream.md`**

Добавить раздел:

```markdown
## Baseline (2026-11-28)

- `swift build --disable-sandbox`: Build complete (8,22 с)
- `swift test --disable-sandbox`: <N тестов, M падений — вписать фактическое>
- Xcode 27.2, Swift 6.4.2, opus <версия из brew>
```

- [ ] **Шаг 5: Закоммитить**

Run: `git add docs/upstream.md && git commit -m "Docs: record the baseline build and test results"`

---

### Задача 5: Вернуть наши веб-порты в общий `LuchProto`

**Files:**
- Modify: `Sources/LuchProto/Proto.swift` (рядом с `controlPort`)
- Create: `Tests/LuchTests/WebPortsTests.swift`

**Interfaces:**
- Consumes: `public enum Proto` из upstream с `controlPort: UInt16 = 47800`.
- Produces: `Proto.webPort: UInt16 = 47801`, `Proto.caPort: UInt16 = 47803` — на них опирается веб-приёмник (их `LuchWeb`, уже в дереве).

- [ ] **Шаг 1: Написать падающий тест**

Создать `Tests/LuchTests/WebPortsTests.swift`:

```swift
// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
import LuchProto

final class WebPortsTests: XCTestCase {
    func testWebReceiverPortsSitNextToControl() {
        XCTAssertEqual(Proto.controlPort, 47800)
        XCTAssertEqual(Proto.webPort, 47801)
        XCTAssertEqual(Proto.caPort, 47803)
    }

    func testPortsAreDistinct() {
        XCTAssertEqual(Set([Proto.controlPort, Proto.webPort, Proto.caPort]).count, 3)
    }
}
```

- [ ] **Шаг 2: Убедиться, что тест падает**

Run: `swift test --disable-sandbox --filter WebPortsTests 2>&1 | tail -5`
Expected: ошибка компиляции `value of type 'Proto.Type' has no member 'webPort'`.

- [ ] **Шаг 3: Добавить константы**

В `Sources/LuchProto/Proto.swift`, сразу после `public static let controlPort: UInt16 = 47800`, добавить:

```swift
    /// The browser receiver: page and websocket on one HTTPS port.
    public static let webPort: UInt16 = 47801
    /// Plain HTTP, only to hand out the local CA certificate and its instructions.
    /// Not 47802: that is the protocol's TLS control port (PROTOCOL.md 1a).
    public static let caPort: UInt16 = 47803
```

Комментарии — из нашего прежнего `Proto.swift` (они объясняют, почему порт именно такой); строку про 47802 добавили на ревью, когда выяснилось, что порт занят TLS-портом приёмника.

- [ ] **Шаг 4: Прогнать тест**

Run: `swift test --disable-sandbox --filter WebPortsTests 2>&1 | tail -4`
Expected: `Executed 2 tests, with 0 failures`.

- [ ] **Шаг 5: Закоммитить**

Run: `git add Sources/LuchProto/Proto.swift Tests/LuchTests/WebPortsTests.swift && git commit -m "Proto: keep the web receiver ports (47801, 47803) in the shared protocol"`

---

### Задача 6: Правила архитектуры под новую раскладку

**Files:**
- Modify: `Bylaws.swift`

**Interfaces:**
- Consumes: 17 таргетов upstream (`Proto → Net → Media → Engine → Find/TV/Cast → Present/Report/Web/Local → App`).
- Produces: `Bylaws.swift`, который проходит на новом дереве; правило `no-ui-in-engine` из спеки §9 удалено.

- [ ] **Шаг 1: Прогнать текущие правила и зафиксировать, что они говорят**

Run: `bylaws lint --skip-tests 2>&1 | tail -8`
Expected: нарушения (наши слои описывают прежние 13 таргетов).

- [ ] **Шаг 2: Переписать `Bylaws.swift` под 7 слоёв**

Слои и разрешённые импорты (порядок как в `Package.swift` upstream):

```swift
let sources = Codebase(including: ["Sources/**"], excluding: ["**/*.docc/**"])

let appLayers = Layering(
  Layer("Proto", files: ["Sources/LuchProto/**"]),
  Layer("Net", files: ["Sources/LuchNet/**"], mayImport: ["Proto"]),
  Layer(
    "Media",
    files: ["Sources/LuchMedia/**", "Sources/CVirtualDisplay/**"],
    mayImport: ["Proto"]
  ),
  Layer(
    "Engine",
    files: ["Sources/LuchEngine/**", "Sources/LuchNowPlaying/**"],
    mayImport: ["Proto", "Net", "Media"]
  ),
  Layer(
    "Devices",
    files: ["Sources/LuchFind/**", "Sources/LuchTV/**", "Sources/LuchCast/**"],
    mayImport: ["Proto", "Net", "Engine"]
  ),
  Layer(
    "Products",
    files: ["Sources/LuchPresent/**", "Sources/LuchReport/**", "Sources/LuchWeb/**", "Sources/LuchLocal/**"],
    mayImport: ["Proto", "Net", "Devices"]
  ),
  Layer(
    "Apps",
    files: ["Sources/luch/**", "Sources/LuchApp/**", "Sources/luchctl/**"],
    mayImport: ["Proto", "Net", "Media", "Engine", "Devices", "Products"]
  )
)

Rule("layer-boundaries", "Layers import only downwards") {
  try await sources.checkLayering(appLayers)
}
```

Правило `package-dependencies` оставить как есть; правило `no-ui-in-engine` удалить (AppKit в `LuchEngine` теперь официально — спека §9).

- [ ] **Шаг 3: Прогнать правила**

Run: `bylaws lint --skip-tests 2>&1 | tail -6`
Expected: `Checked 2 rules: 0 violations` либо конкретные нарушения, которые записываются как baseline в комментарии к коммиту.

- [ ] **Шаг 4: Закоммитить**

Run: `git add Bylaws.swift && git commit -m "Bylaws: describe the upstream layer layout; drop no-ui-in-engine"`

---

### Задача 7: Дымовая проверка сборки `.app`

**Files:** нет изменений (проверка артефакта).

**Interfaces:**
- Consumes: `Tools/make-app.sh` upstream.
- Produces: подтверждение, что дерево даёт запускаемый бандл — вход в фазу 2.

- [ ] **Шаг 1: Собрать бандл ad-hoc**

Run: `./Tools/make-app.sh 2>&1 | tail -5`
Expected: сообщение о собранном `.build/Luch.app`.

- [ ] **Шаг 2: Проверить подпись**

Run: `codesign -dv .build/Luch.app 2>&1 | head -3`
Expected: `Identifier=...`, подпись ad-hoc (в фазе 5 заменяется на стабильный сертификат).

- [ ] **Шаг 3: Записать результат**

Дописать в `docs/upstream.md` строку о собранном `.app` и коммит не делать, если файл не менялся; если менялся — `git commit -m "Docs: record the app bundle smoke check"`.

---

### Задача 8: Убрать мёртвую копию `Luch` (вне репозитория)

**Files:** каталог `luch-mac/Luch` (не отслеживается git; рабочая копия без истории).

**Interfaces:**
- Consumes: Задачи 1–7 (наше дерево уже в git и в upstream-базе).
- Produces: единственное живое macOS-дерево — `standalone`.

- [ ] **Шаг 1: Сделать архив на случай возврата**

Run: `tar -czf /Users/iqqator/Developer/OWN/123/.tmp/luch-copy-2026-11-28.tar.gz -C /Users/iqqator/Developer/OWN/123/luch-mac Luch && ls -lh /Users/iqqator/Developer/OWN/123/.tmp/luch-copy-2026-11-28.tar.gz`
Expected: архив порядка 0.5–1 ГБ (внутри `Luch/.build` и `build/`).

- [ ] **Шаг 2: Запросить явное разрешение на удаление**

Спросить: «Задача 8 удаляет каталог `luch-mac/Luch` (архив уже лежит в `.tmp/luch-copy-2026-11-28.tar.gz`). Разрешить `rm -rf`?» Дождаться «да» в текущем ходе.

- [ ] **Шаг 3: Удалить и проверить**

Run: `rm -rf /Users/iqqator/Developer/OWN/123/luch-mac/Luch && ls -d /Users/iqqator/Developer/OWN/123/luch-mac/Luch 2>&1`
Expected: `No such file or directory`.
