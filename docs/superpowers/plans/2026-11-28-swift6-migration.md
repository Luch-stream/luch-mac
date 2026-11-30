# Фаза 2: перевод дерева на Swift 6 strict

> **Для агентов-исполнителей:** ОБЯЗАТЕЛЬНЫЙ СКИЛЛ: `superpowers:subagent-driven-development` (рекомендуется) или `superpowers:executing-plans` — реализуй этот план задачей за задачей. Шаги отмечены чекбоксами (`- [ ]`).

## Статус (2026-11-30)

План выполнен: `swift build`, `swift build --build-tests` и `swift test` проходят, `bylaws lint --skip-tests` —
0 нарушений. Все 25 таргетов пакета в Swift 6, итог — ниже.

Оговорка одна: `LuchApp` остаётся nonisolated, а его AppKit-типы — с `@unchecked Sendable` (меню и состояние
трогаются на main). Поэтому сборка даёт предупреждения main-actor изоляции; ошибок нет, поведение не менялось.

Async-канал из «Дополнения» тоже сделан: `ControlChannel` и словарный `ControlMessage` удалены, канал —
актор `AsyncControlChannel` на типизированных `Message`, каркас строки — `ControlLine`.

Задачи ниже оставлены как история работ, а не инструкция на сейчас.

**Итог:** все 25 таргетов пакета компилируются в режиме Swift 6; `@unchecked Sendable` остался у точек, где он
осознан: AppKit-типы `LuchApp` (меню и состояние трогаются на main) и типы, чьё изменяемое состояние уже под
замком.

**Как делалось:** манифест поднят до `swift-tools-version:6.0`, где Swift 6 — режим по умолчанию. Ещё не
мигрированные таргеты были помечены общей константой `stillFive = [.swiftLanguageMode(.v5)]`; каждая задача
удаляла её у своего таргета, поэтому пакет оставался собираемым на каждом шаге. Сейчас константы нет: в
манифесте только `.v6` у приёмника, остальные таргеты берут режим пакета.

**Стек:** Swift 6.4.2 / Xcode 27.2, SwiftPM (swift-tools 6.0), AppKit, VideoToolbox, ScreenCaptureKit, `bylaws` 0.7.0.

**Спека:** `docs/superpowers/specs/2026-11-28-luch-mac-integration-design.md` (§5 — политика Swift 6). Предыдущая фаза: `docs/superpowers/plans/2026-11-28-integration-phase-0-1.md`; её результат перенесён на `origin/main` этого репозитория (ветка `on-main`).

## Global Constraints

- `@unchecked Sendable` — только там, где он осознан: AppKit-типы `LuchApp` и типы, чьё изменяемое состояние уже под `NSLock`/`os_unfair_lock`. Логгер `LuchProto/Log.swift` — `nonisolated(unsafe)`.
- Медийный путь (`LuchMedia`, `LuchEngine`): не добавлять `await`/хопы в пер-кадровые функции. Смена планировщика в этих местах меняет задержку, а цель фазы — не она.
- Тесты: каждый таргет после перевода собирается вместе с тестами (`swift build --build-tests --disable-sandbox`) и не ломает уже переведённые модули.
- Сборка в этой среде: всегда `--disable-sandbox` (SwiftPM запускает `sandbox-exec`, которого в песочнице нет).
- Известный флейк `PairingFlowTests.testReportsAreKeptAndTaken` (≈1/3 прогонов) принят владельцем — не чинить здесь, при падении полного набора отличать его от новых падений по отчёту теста.
- `bylaws lint --skip-tests` должен оставаться на `0 violations` после каждой задачи.

## Review Focus

То, что спека подразумевает, но тесты этого плана не покрывают:

1. **Блокировка главного потока.** `LuchApp` переводится в `@MainActor` целиком; `ScreenCaptureKit`/`VideoToolbox`-колбэки, пришедшие с фоновых очередей, не должны исполняться на main — иначе просадка кадров. Приёмка: в пер-кадровых путях нет `Task { @MainActor ... }`.
2. **Смертельная гонка порядка блокировок.** `LuchEngine` держит 100+ мест с `NSLock`; при переводе на акторы порядок захвата меняется. Приёмка: ни один тип не держит два замка одновременно (проверяется глазами в диффе).
3. **Логгер под нагрузкой.** `logFile`/`sink` — глобальное изменяемое состояние; наивный `nonisolated(unsafe)` без дисциплины даёт порванные строки в файле. Приёмка: тест на 1000 параллельных `log()` не падает и не теряет строки.
4. **Ошибки Swift 6 из ObjC-мостов.** `LuchNowPlaying`, `CVirtualDisplay`, `COpus` — Objective-C, режим их не касается, но их импорт в Swift 6 таргетах может потребовать `@preconcurrency`. Приёмка: таргет собирается без новых `@preconcurrency import`.
5. **Тестовый таргет.** `LuchTests` тоже переводится (в последней задаче); тесты, которые трогают глобальные синглтоны (`Reports.onNew`), обязаны быть `@MainActor` или сериализованы. Приёмка: полный набор даёт то же число падений, что baseline (только известный флейк).

---

### Задача 1: `LuchProto` — первый модуль и известные 7 ошибок

**Files:**
- Modify: `Package.swift` (`.target(name: "LuchProto", ...)` — добавить `swiftSettings`)
- Modify: `Sources/LuchProto/Proto.swift`, `Sources/LuchProto/Log.swift`, `Sources/LuchProto/Sync.swift`
- Test: `Tests/LuchTests/LogConcurrencyTests.swift`

**Interfaces:**
- Consumes: `public struct PacketFlags: OptionSet`, `public enum Proto`, `public var logFile: String?`, `public func log(_:)`.
- Produces: `PacketFlags: Sendable`; `logFile`/`sink` помечены `nonisolated(unsafe)` с комментарием о дисциплине замка; `RotatingLog` остаётся классом с внутренним замком.

- [ ] **Шаг 1: Написать падающий тест на конкурентный лог**

Создать `Tests/LuchTests/LogConcurrencyTests.swift`:

```swift
// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
import LuchProto

final class LogConcurrencyTests: XCTestCase {
    func testConcurrentLogsDoNotLoseOrInterleaveLines() throws {
        let path = NSTemporaryDirectory() + "luch-log-test-\(UUID().uuidString).log"
        logFile = path
        defer { logFile = nil; try? FileManager.default.removeItem(atPath: path) }
        DispatchQueue.concurrentPerform(iterations: 1000) { i in
            log("line \(i)")
        }
        let text = RotatingLog.tail(path, maxBytes: 1 << 20)
        let lines = text.split(separator: "\n").filter { $0.contains("line ") }
        XCTAssertEqual(lines.count, 1000)
    }
}
```

- [ ] **Шаг 2: Включить Swift 6 для таргета и увидеть ошибки**

`LuchProto` — единственный таргет без `stillFive`: он получает режим v6 от пакета. Убрать у него настройку (если она осталась) и собрать.

Run: `swift build --disable-sandbox 2>&1 | grep -c "error:"`
Expected: 7, затем 2 после правки `Log.swift`, затем 5 из `PacketFlags` (порядок зависит от того, какой файл компилятор сообщает первым).

- [ ] **Шаг 3: Починить `PacketFlags`**

В `Sources/LuchProto/Proto.swift` объявить `public struct PacketFlags: OptionSet, Sendable`. Это закрывает пять из семи ошибок (статические свойства `idr`, `config`, `parity` в `Proto.swift`; `timeline`, `clockReply` в `Sync.swift`).

- [ ] **Шаг 4: Починить логгер**

В `Sources/LuchProto/Log.swift` пометить оба глобала и форматтер, оставив дисциплину замка как есть:

```swift
/// Written only under `sinkLock`; the getter is a best-effort read of a String?.
nonisolated(unsafe) public var logFile: String? { didSet { /* как было */ } }

nonisolated(unsafe) private var sink: RotatingLog?

/// NSDateFormatter is thread-safe for formatting since macOS 10.9.
nonisolated(unsafe) private static let stamper: DateFormatter = { /* как было */ }()
```

- [ ] **Шаг 5: Собрать и прогнать тесты таргета**

Run: `swift build --disable-sandbox 2>&1 | tail -2 && swift test --disable-sandbox --filter LogConcurrencyTests 2>&1 | tail -3`
Expected: `Build complete!` и `Executed 1 test, with 0 failures`.

- [ ] **Шаг 6: Проверить, что правила архитектуры живы**

Run: `bylaws lint --skip-tests 2>&1 | tail -2`
Expected: `Checked 2 rules: 0 violations`.

- [ ] **Шаг 7: Коммит**

```bash
git add Package.swift Sources/LuchProto Tests/LuchTests/LogConcurrencyTests.swift
git commit -m "LuchProto: compile in Swift 6 (Sendable flags, locked logger globals)"
```

---

### Задача 2: `LuchNet` — транспорт и контрольный канал

**Files:**
- Modify: `Package.swift` (`.target(name: "LuchNet", ...)` — зависимости плюс `swiftSettings`)
- Modify: `Sources/LuchNet/{Transport,Control,Discovery,Reports}.swift` и прочие файлы таргета по ошибкам

**Interfaces:**
- Consumes: `LuchProto` в режиме Swift 6 (из Задачи 1), `Proto.controlPort`, `PacketFlags`, `log`.
- Produces: `LuchNet` в режиме Swift 6; публичные типы, которые пересекают потоки, помечены `Sendable`; `Reports.onNew` остаётся мутабельным глобалом — либо под замком, либо `nonisolated(unsafe)` с комментарием.

- [ ] **Шаг 1: Включить режим для таргета**

Добавить `swiftSettings: [.swiftLanguageMode(.v6)]` в `.target(name: "LuchNet", dependencies: ["LuchProto"], path: "Sources/LuchNet")`.

Run: `swift build --disable-sandbox 2>&1 | grep -c "error:"; swift build --disable-sandbox 2>&1 | grep "error:" | head -10`
Expected: число ошибок и первые имена — записать в ledger.

- [ ] **Шаг 2: Классифицировать ошибки по таблице решений**

Каждую ошибку отнести к классу и лечить только так:

| Класс ошибки | Лечение |
|---|---|
| Глобал (`static var`, top-level `var`) | `nonisolated(unsafe)` + комментарий о замке, либо актор |
| Класс пересекает потоки и неизменяем | `: Sendable` |
| Класс с изменяемым состоянием под замком | `@unchecked Sendable` **с комментарием**, какой замок защищает |
| Колбэк `NWConnection`/`DispatchQueue` захватывает не-`Sendable` | захват значения (`[value]`), а не `self` |
| Публичный API отдаёт не-`Sendable` | сделать тип значением или актором |

- [ ] **Шаг 3: Собрать и прогнать относящиеся тесты**

Run: `swift build --disable-sandbox 2>&1 | tail -1 && swift test --disable-sandbox --filter "DiscoveryTests|TransportTests|ReportsTests|PairingFlowTests" 2>&1 | tail -3`
Expected: `Build complete!` и падения только известного флейка.

- [ ] **Шаг 4: Коммит**

```bash
git add -A Package.swift Sources/LuchNet
git commit -m "LuchNet: compile in Swift 6"
```

---

### Задача 3: `LuchMedia` — захват и кодеки

**Files:**
- Modify: `Package.swift`, `Sources/LuchMedia/*.swift`

**Interfaces:**
- Consumes: `LuchProto` (Swift 6), `COpus`, `CVirtualDisplay`.
- Produces: `LuchMedia` в режиме Swift 6; колбэки `ScreenCaptureKit`/`VideoToolbox` не переносят работу на main.

- [ ] **Шаг 1: Включить режим и снять список ошибок**

Включить `swiftSettings` у `.target(name: "LuchMedia", ...)`; Run: `swift build --disable-sandbox 2>&1 | grep "error:" | head -15`
Expected: список ошибок; записать в ledger.

- [ ] **Шаг 2: Лечить по таблице из Задачи 2, шаг 2; пер-кадровые функции не трогать планировщиком**

- [ ] **Шаг 3: Собрать, прогнать тесты медиа**

Run: `swift build --disable-sandbox 2>&1 | tail -1 && swift test --disable-sandbox --filter "AudioTests|VideoTests|WarmTests|CalibrationSim" 2>&1 | tail -3`
Expected: `Build complete!`, 0 падений.

- [ ] **Шаг 4: Коммит**

```bash
git add -A Package.swift Sources/LuchMedia
git commit -m "LuchMedia: compile in Swift 6"
```

---

### Задача 4: `LuchEngine` — движок, группы, ввод, latency lab

**Files:**
- Modify: `Package.swift`, `Sources/LuchEngine/*.swift` (18 файлов, 4482 строки)

**Interfaces:**
- Consumes: `LuchProto`, `LuchNet`, `LuchMedia` — все в Swift 6.
- Produces: `LuchEngine` в режиме Swift 6; правило: ни один тип не держит два замка одновременно.

- [ ] **Шаг 1: Включить режим и снять список ошибок**

Run: `swift build --disable-sandbox 2>&1 | grep "error:" | tee /dev/stderr | wc -l`
Expected: число ошибок (ожидается наибольшее в пакете); записать в ledger. Если больше 60 — разбить задачу на два коммита: `Engine`-ядро (`Engine`, `CodecPlanner`, `ReceiverCaps`, `Group`, `UltraMode`) и ввод/лаборатория (`Input*`, `LatencyLab`, `LatencyPage`, `Calibration`, `MediaKeys`, `NowPlaying`, `Plain`, `AudioMode`).

- [ ] **Шаг 2: Лечить по таблице; для `Group`/`LatencyLab` предпочитать актор, если состояние не под замком**

- [ ] **Шаг 3: Собрать, прогнать тесты движка**

Run: `swift build --disable-sandbox 2>&1 | tail -1 && swift test --disable-sandbox --filter "EngineTests|WeightsTests|PresetTests|LatencyLabTests|CalibrateGroupTests|ChatTests" 2>&1 | tail -3`
Expected: `Build complete!`, 0 падений (известный флейк — только `PairingFlowTests`).

- [ ] **Шаг 4: Коммит**

```bash
git add -A Package.swift Sources/LuchEngine
git commit -m "LuchEngine: compile in Swift 6"
```

---

### Задача 5: `LuchCast`, `LuchFind`, `LuchTV` — устройство-каналы

**Files:**
- Modify: `Package.swift`, `Sources/LuchCast/*.swift`, `Sources/LuchFind/*.swift`, `Sources/LuchTV/*.swift`

**Interfaces:**
- Consumes: `LuchEngine`, `LuchNet`, `LuchProto` в Swift 6.
- Produces: три таргета в режиме Swift 6; блокирующие HTTP/SSDP/CASTV2-потоки остаются блокирующими (их ждут), но их типы `Sendable`.

- [ ] **Шаг 1: Включить режим у трёх таргетов и снять ошибки**

Run: `swift build --disable-sandbox 2>&1 | grep -c "error:"`
Expected: число; записать.

- [ ] **Шаг 2: Лечить по таблице; `NWConnection`-стримы и блокирующие потоки — только `Sendable` на типах, без смены планировщика**

- [ ] **Шаг 3: Тесты**

Run: `swift test --disable-sandbox --filter "CastTests|FindTests|TVTests|CastBrowserTests|DLNATests" 2>&1 | tail -3`
Expected: 0 падений.

- [ ] **Шаг 4: Коммит**

```bash
git add -A Package.swift Sources/LuchCast Sources/LuchFind Sources/LuchTV
git commit -m "LuchCast, LuchFind, LuchTV: compile in Swift 6"
```

---

### Задача 6: `LuchWeb` и мелкие продукты

**Files:**
- Modify: `Package.swift`, `Sources/LuchWeb/*.swift`, `Sources/LuchPresent/*.swift`, `Sources/LuchReport/*.swift`, `Sources/LuchLocal/*.swift`

**Interfaces:**
- Consumes: Swift 6 соседи.
- Produces: четыре таргета в режиме Swift 6; `WebAuth`/`WebIdentity` не теряют поведения (TLS/CA), `ReportSender` не блокирует вызывающего.

- [ ] **Шаг 1: Включить режим у четырёх таргетов; снять ошибки**

Run: `swift build --disable-sandbox 2>&1 | grep -c "error:"`

- [ ] **Шаг 2: Лечить по таблице; в `LuchWeb` не менять TLS-настройки ради компилятора**

- [ ] **Шаг 3: Тесты**

Run: `swift test --disable-sandbox --filter "WebTests|PresentTests|ReportTests|LocalTests" 2>&1 | tail -3`
Expected: 0 падений.

- [ ] **Шаг 4: Коммит**

```bash
git add -A Package.swift Sources/LuchWeb Sources/LuchPresent Sources/LuchReport Sources/LuchLocal
git commit -m "LuchWeb, LuchPresent, LuchReport, LuchLocal: compile in Swift 6"
```

---

### Задача 7: `luch` и `luchctl` — командные строки

**Files:**
- Modify: `Package.swift`, `Sources/luch/*.swift`, `Sources/luchctl/*.swift`

**Interfaces:**
- Consumes: Swift 6 соседи.
- Produces: оба executable-таргета в режиме Swift 6; `main.swift` остаётся точкой входа (не переносится в `@main`).

- [ ] **Шаг 1: Включить режим, собрать, список ошибок**

Run: `swift build --disable-sandbox 2>&1 | grep -c "error:"`

- [ ] **Шаг 2: Лечить по таблице**

- [ ] **Шаг 3: Проверить, что CLI не потерял команды**

Run: `.build/debug/luchctl --help 2>&1 | head -5 && .build/debug/luch --help 2>&1 | head -5`
Expected: обе утилиты печатают подсказку и завершаются с кодом 0.

- [ ] **Шаг 4: Коммит**

```bash
git add -A Package.swift Sources/luch Sources/luchctl
git commit -m "luch, luchctl: compile in Swift 6"
```

---

### Задача 8: `LuchApp` — меню-барный UI на `@MainActor`

**Files:**
- Modify: `Package.swift`, `Sources/LuchApp/*.swift` (19 файлов, 3812 строк)

**Interfaces:**
- Consumes: все библиотеки в Swift 6.
- Produces: `LuchApp` в режиме Swift 6; UI-слой `@MainActor`, фоновые колбэки не поднимаются на main в пер-кадровых путях.

- [ ] **Шаг 1: Включить режим и снять ошибки**

Run: `swift build --disable-sandbox 2>&1 | grep -c "error:"`
Expected: наибольшее число после `LuchEngine`; записать.

- [ ] **Шаг 2: Пометить `AppDelegate` и UI-типы `@MainActor`; колбэки с фоновых очередей оставить на своих очередях**

Правило: `Task { @MainActor in ... }` допустим только для обновления меню, не в путях обработки кадров/звука.

- [ ] **Шаг 3: Собрать приложение и бандл**

Run: `swift build --disable-sandbox 2>&1 | tail -1 && ./Tools/make-app.sh 2>&1 | tail -2`
Expected: `Build complete!` и `built .build/Luch.app`.

- [ ] **Шаг 4: Коммит**

```bash
git add -A Package.swift Sources/LuchApp
git commit -m "LuchApp: compile in Swift 6 (@MainActor UI)"
```

---

### Задача 9: Закрепить режим на уровне пакета и прогнать всё

**Files:**
- Modify: `Package.swift` (пакетный `swiftLanguageModes`, снять потаргетные `swiftSettings`)
- Modify: `Tests/LuchTests/*.swift` (тестовый таргет тоже переводится)
- Modify: `docs/upstream.md` (раздел о Swift 6)

**Interfaces:**
- Consumes: все таргеты уже в режиме v6.
- Produces: пакет объявляет `swiftLanguageModes: [.v6]` один раз; потаргетные настройки удалены; тестовый таргет в v6.

- [ ] **Шаг 1: Убрать потаргетные `swiftSettings` и добавить пакетный режим**

В конце инициализатора `Package` (после `targets:`) добавить:

```swift
    swiftLanguageModes: [.v6]
```

и удалить `swiftSettings: [.swiftLanguageMode(.v6)]` у всех таргетов.

- [ ] **Шаг 2: Добавить режим тестовому таргету**

`LuchTests` наследует пакетный режим; Run: `swift build --build-tests --disable-sandbox 2>&1 | grep -c "error:"` — починить тестовые ошибки (ожидаются `@MainActor` в тестах, трогающих UI-синглтоны).

- [ ] **Шаг 3: Полный прогон**

Run: `swift test --disable-sandbox 2>&1 | tail -4`
Expected: `307 тестов, 2 пропущено` и падения только `PairingFlowTests.testReportsAreKeptAndTaken` (известный флейк; при его отсутствии — 0 падений).

- [ ] **Шаг 4: Правила и бандл**

Run: `bylaws lint --skip-tests 2>&1 | tail -2 && ./Tools/make-app.sh 2>&1 | tail -2`
Expected: `0 violations`; бандл собирается.

- [ ] **Шаг 5: Записать результат и закоммитить**

Добавить в `docs/upstream.md` раздел «Swift 6 (2026-…)»: режим пакета, что осталось `nonisolated(unsafe)` и почему.

```bash
git add -A Package.swift Tests docs/upstream.md
git commit -m "Package: make Swift 6 the language mode of the whole package"
```

---

## Дополнение: сеть — акторы и async; кадры — высокий приоритет, без long work (сделано)

Решение владельца (2026-11-28, после чекпоинта `c7071e4`):

- **UI — только главный поток.** Никакой работы, кроме построения и обновления интерфейса.
- **Сеть управления — actor + async.** Никаких `DispatchSemaphore`/`NSCondition` в контрольном канале: `await send`, `AsyncStream` на вход.
- **Кадровое — максимальный приоритет обработки, не обязательно main, и никаких долгих обработок.** Блокирующее чтение сокета и запись — на выделенных очередях/потоках, чтобы не занимать main.
- **`defaultIsolation(MainActor)` на весь `LuchApp` — отклонён**: модуль содержит `Calibrate`/`SelfLoop` (запись и обработка звука), и такой дефолт увёл бы их в main.

### Граница

| Слой | Решение |
|---|---|
| `ControlChannel`, `Connector`, `TLSLink` | actor + async; блокирующий `recv` остаётся на своём потоке, наружу — `AsyncStream` |
| `Discovery`, `LuchFind` | C-колбэки остаются, наружу — `AsyncStream<Receiver>` |
| `LocalServer`, `WebReceiver` | слушатель — actor, соединение — async-обработчик |
| `ReportSender.Upload` | async-функция вместо колбэков прогресса |
| `Transport` (UDP-шарды) | **не трогаем**: синхронный, высокий приоритет, без `await` в пер-кадровом пути |
| `ScreenCapture`, `VideoToolbox`, opus | колбэки на своих очередях, без async |

### Порядок

1. `ControlChannel` → actor с `AsyncStream`; старый класс удаляется, вызывающие переводятся (37 мест).
2. `Connector`/`TLSLink` → актор и async-подключение.
3. `Discovery` → `AsyncStream`.
4. `LocalServer`/`WebReceiver` → actor.
5. `ReportSender.Upload` → async.
6. `LuchApp` и `LuchTests` — на Swift 6 с точечным `@MainActor` на UI-объявлениях (не дефолтом модуля).

### Приёмка

- `swift build` и `swift test` зелёные (кроме известного флейка), `bylaws lint` — 0.
- В пер-кадровом пути нет `await`: проверяется грепом по `LuchMedia`/`Transport` и глазами в диффе.
- В контрольном канале нет `NSLock`/`NSCondition`/`DispatchSemaphore`.
