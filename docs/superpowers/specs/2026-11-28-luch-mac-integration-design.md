# Спека: интеграция upstream macOS-кода в Luch

- Дата: 2026-11-28; состояние сверено 2026-11-30
- Ветка: `on-main` (репозиторий `luch-mac`)
- База: `origin/main` этого репозитория @ `eba7ae1` (2026-11-29)
- Протокол-эталон: `PROTOCOL.md`, 932 строки, разделы 1–6 и 4a–4m; копия — `docs/PROTOCOL.md`
- Лицензии: обе стороны GPL-3.0, перенос законен

## Статус (2026-11-30)

Спека писалась 28 ноября под базу `luch-linux/macos@c3fbc4d`. 29 ноября upstream вынес macOS в `luch-mac`
(`luch-linux@7f4b046`, «The macOS sender moves to its own repository») вместе с приёмником: `LuchReceive`,
`LuchAudio`, `LuchReceiveUI` и `LuchViewer` уже в `origin/main` этого репозитория, и интеграция переехала сюда.

Сделано:

- **§4, протокол.** `Sources/LuchProto/ControlProtocol.swift` — полная типизированная модель: 51 тип сообщения,
  ~310 полей, полей без типа нет; генерируется `Tools/gen-protocol.py` из `docs/PROTOCOL.md` и типов реализаций
  (`Tools/key-types.json`). Живая сверка с Rust — `docs/PROTOCOL-LIVE.md`. Канал — актор `AsyncControlChannel`
  на типизированных `Message`, каркас строки — `ControlLine` (обязательный `\n`, 64 КиБ, обрыв). Старые
  синхронный `ControlChannel` и словарный `ControlMessage` удалены.
- **§5, Swift 6.** Все 25 таргетов в Swift 6; оговорка про `LuchApp` — в §5.
- **§9, тесты и правила.** `swift test` — 371 тест (2 пропущено), 0 падений; `bylaws lint --skip-tests` —
  0 нарушений. В CI это гоняет `.github/workflows/tests.yml`.

Отменено:

- **§6 и фаза 3** — приёмник внутрь дерева не переносим: он там уже есть, upstream влил его сам. Работать по
  фазе 3 не нужно.

Осталось: ручные проверки из §11 (приём с `luchd`, каст на DLNA и Chromecast, группа, presenter view, latency
lab, веб-приёмник, сопряжение, пробуждение ТВ) и открытые вопросы §13.

## 1. Цель

Сделать один живой macOS-продукт, который одновременно:

- **универсален** — отправляет на Luch-приёмники, на Chromecast, на DLNA-телевизоры, файлы и ссылки, презентации, умеет группы ТВ;
- **быстр** — ультранизкая задержка зеркалирования, latency lab, калибровка;
- **принимает** — Mac остаётся приёмником экрана (наш `LuchReceive`), как и сейчас.

Средство: взять upstream-дерево как базу, наложить сверху наше (приёмник, звук, viewer, наши настройки, наш дизайн-слой), унифицировать протокол на `PROTOCOL.md` и перевести всё на Swift 6 strict.

## 2. Не-цели

- Android-отправитель под новый протокол — отдельная спека (без него «телефон → Mac» не работает; это известный и принятый разрыв).
- Linux (`luchd`, `luch-kms`, `luch-recv`) и Windows (`luch-win`) — не трогаем, только читаем их протокол.
- Правки в `PROTOCOL.md` — берём как есть.
- GNOME-расширение, браузерное расширение, ТВ-приложение — вне этой спеки.
- Сохранение обратной совместимости на проводе — осознанно отменено.

## 3. Архитектура после интеграции

База — `origin/main` этого репозитория @ `eba7ae1`: upstream вынес сюда macOS, включая приёмник. Наши модули
добавляются внутрь, а не сбоку.

### Граф таргетов, как он задумывался 28 ноября (20 без тестового)

К 30 ноября в пакете 25 таргетов (24 без тестового): к списку ниже добавились `LuchReceiveUI`, `LuchCrash` с
`CLuchCrash` и `LuchCrashProbe` — исполняемый таргет для тестов аварийных отчётов.

| Слой | Таргеты | Источник |
|---|---|---|
| Протокол | `LuchProto` | их (5 файлов, 731 строка) + наши константы портов |
| Транспорт | `LuchNet` | их (14 файлов, 2258) |
| Медиа | `LuchMedia`, `CVirtualDisplay`, `COpus` | их (7 / 1 / modulemap) + наш `PcmAudio` |
| Движок | `LuchEngine` | их (18 файлов, 4482): `UltraMode`, `LatencyLab`, `Group`, `Input*`, `Calibration` |
| Устройства | `LuchFind`, `LuchTV`, `LuchCast` | их (2785 / 2257 / 1001) |
| Продукты | `LuchPresent`, `LuchReport`, `LuchWeb`, `LuchLocal`, `LuchNowPlaying` | их |
| Приём | **`LuchReceive`**, **`LuchAudio`** | (1118 / 211); уже в `origin/main` |
| Приложения | `LuchApp`, `luch`, `luchctl`, **`LuchViewer`** | их + наш viewer (288) |

Зависимости наших модулей (проверено по импортам):

```
LuchReceive    → LuchProto
LuchAudio      → LuchProto, LuchReceive, COpus
LuchReceiveUI  → LuchProto, LuchReceive, LuchAudio
LuchViewer     → LuchProto, LuchReceiveUI
```

Все они укладываются в их слои без циклов: приём не знает ни про `LuchTV`, ни про `LuchCast`, ни про `LuchEngine`.

### Что выбрасывается

- Наш `LuchEngine` (3 файла, 1303) — заменяется их.
- Наш `LuchMedia` (6 файлов, 893) — заменяется их, кроме `PcmAudio` (121), который переносится в `LuchMedia`.
- Наш `LuchNet` (3 файла, 732) — заменяется их.
- Наш `LuchProto` (3 файла, 186) — заменяется их.
- Наш `LuchWeb` (1681) — заменяется их `LuchWeb` (1132), наш пейринг — см. §6.
- Наш `AppDelegate.swift` (1224) — заменяется их UI-слоем (19 файлов, 3812), наши настройки переезжают внутрь (§7).

## 4. Протокол

### Источник истины

`luch-android/PROTOCOL.md`, 932 строки. Никакой второй спеки: если код расходится с документом — правится код.

### Замена `LuchProto`

Их файлы заменяют наши целиком: `Proto.swift`, `Log.swift`, `Sync.swift`, `MediaSeal.swift`,
`LatencyPattern.swift` в `LuchProto` и `Transport.swift` в `LuchNet`.

Наши добавки, которые сохраняются:

- `Proto.webPort = 47801` (HTTPS-страница + WebSocket веб-приёмника) и `Proto.caPort = 47803` (выдача CA) —
  константы стоят в их `Proto.swift` рядом с `controlPort = 47800`. Порт CA не 47802: 47802 — TLS-порт
  приёмника по `PROTOCOL.md` 1a.

### Изменения на проводе

| Что | Было у нас | Стало |
|---|---|---|
| байты 22–23 заголовка | `0` | `delay` — playout delay в 0.1 мс (PROTOCOL 4k) |
| флаги `PacketFlags` | наши биты | их набор (+`timeline`, `clockReply`), тип становится `Sendable` |
| медиа-канал | без шифрования | `MediaSeal` (PROTOCOL 4) |
| синхронизация | нет | `Sync` (PROTOCOL 4k) |
| вход с приёмника | нет | `input` (PROTOCOL 4i) |
| презентация | нет | `present` (PROTOCOL 4h) |
| пробуждение ТВ | нет | `wake`, `direct` (PROTOCOL 4l, 4m) |

### Совместимость

Ломаем. Старые Android-отправители с новым Mac-приёмником не работают и наоборот. Условие выхода из этого состояния — Android-спека (§ «Вне спеки»).

### Поведение при несовпадении версий

Раз совместимость не нужна, `hello` проверяет версию и отказывает явно, а не молча деградирует: отказ с понятным текстом через словарь ошибок (§7).

## 5. Swift 6 strict

Сделано: все 25 таргетов пакета в Swift 6 (`swift-tools-version:6.0`; в манифесте нет ни `.v5`, ни `sender`,
ни `defaultIsolation(MainActor)`), тестовый таргет тоже.

Оговорка: `LuchApp` остаётся nonisolated, а его AppKit-типы — с `@unchecked Sendable` (меню и состояние
трогаются на main). Поэтому сборка даёт предупреждения main-actor изоляции; ошибок нет, поведение не менялось.

Правила, по которым шёл перевод:

1. Разделяемое изменяемое состояние — актор либо тип под замком, помеченный `Sendable`.
2. `DispatchQueue`-колбэки в сетевом и медийном путях остаются, где смена планировщика меняет тайминги; вокруг них — `Sendable`-типы, а не `@unchecked`.
3. UI — `@MainActor` целиком (у них его нет; это новая работа, а не порт).
4. Каждый модуль считается готовым, когда собирается без `@unchecked` и без `nonisolated(unsafe)`, кроме задокументированных точек: логгер, глобалы, AppKit-типы `LuchApp` и типы под замком.

Порядок был: `LuchProto` → `LuchNet` → `LuchMedia` → `LuchEngine` → `LuchFind`/`LuchTV`/`LuchCast` → `LuchPresent`/`LuchReport`/`LuchWeb` → `LuchApp`/`luchctl`.

Старт был известен: `LuchProto` давал 7 ошибок — `PacketFlags: OptionSet` без `Sendable` и глобальные `logFile`/`sink` в `Log.swift`.

## 6. Приёмник

Фаза 3 отменена: приёмник уже в базе. `LuchReceive`, `LuchAudio`, `LuchReceiveUI` и `LuchViewer` upstream влил
в `luch-mac` сам, переносить их из тега нечего. Приёмник живёт на своих таргетах: mDNS-объявление
`_luch._tcp`, два UDP-сокета, сборка шардов, `VideoToolbox`-декодер, `AnnexB` → AVCC.

Адаптации из первого варианта спеки — читать `delay` из байтов 22–23 заголовка и принимать закрытый
`MediaSeal`-канал — в работу не входили: в коде приёмника (`Sources/LuchReceive/VideoSession.swift`) нет ни
того, ни другого.

Звук: `LuchAudio` — отдельный таргет над `LuchProto`, `LuchReceive` и `COpus` (Opus, in-band FEC,
packet-loss concealment, `AVAudioEngine`); в `LuchMedia/Audio.swift` он не вливался.

Viewer: `LuchViewer` — отдельный продукт «Mac как приёмник» без меню-барного отправителя.

Веб-приёмник: в дереве их `LuchWeb` (`WebAuth`/`WebIdentity`/`WebBridge`/`WebReceiver`); наш `SecureChannel`
не переносился.

## 7. UI

База — их меню-дерево (AppKit, `NSStatusItem` + `NSMenu`, без SwiftUI):

- первая строка — что идёт и `Stop`;
- список приёмников, строка на ТВ, плюс строки `Google Cast` и `DLNA` для ТВ без Luch;
- `Settings ▸` с `Advanced ▸` (Codec, Bitrate).

Наши пункты переезжают в `Settings ▸ Advanced` и не возвращаются на первый уровень: `In-band FEC`, `Track receiver heat`, `Restore quality when cool`, `Warm picture`, `Frame size`, `Latency test`, `Test sound`.

Словарь: единственный — их `Plain.swift` (на GNOME `plain.js`, общие тестовые векторы `gnome-extension/tests/problems.json`). Наши тексты переводятся в него, вторых формулировок не заводим.

Строка статистики — их формат: `Delay ≈ 70 ms · 60 fps · TV battery 80%`; технические цифры (`host`, `rtt`, `dec`) — в тултип.

Окна: единственное окно — presenter view. Отдельных окон наш дизайн не получает; если понадобится, это новая спека.

## 8. Платформа

- Сборка `.app` — их `Tools/make-app.sh`; подпись стабильная: разрешение Screen Recording привязано к подписи, ad-hoc после пересборки требует нового гранта.
- `Tools/Luch.entitlements`: `audio-input` и `camera` (калибровка микрофоном, latency lab по камере).
- Приватные API — `CVirtualDisplay` (виртуальный экран) и `LuchNowPlaying` (MediaRemote через `dlopen` в системный perl): обязаны деградировать, а не падать. Приложение обязано работать без них, фичи отключаются.
- `NSServices` в `Info.plist` (`Show on TV with Luch`, `Present on TV with Luch` из Finder), `ShellSetup` (luchctl в PATH), login item.
- CI — `.github/workflows/`: `macos.yml` (сборка, подпись, нотаризация приложения) и `tests.yml` (сборка, `swift test`, `bylaws lint` на каждый push в `main`, pull request и вручную).

## 9. Тесты и линт

- Их тесты: 48 файлов, 8001 строка — прогнаны и починены под Swift 6.
- Наши: 9 файлов, 432 строки — перенесены, коллизии имён решены в пользу их набора.
- `bylaws lint`: `Bylaws.swift` переписан под новую раскладку — слои `Proto → Net → Media → Engine → Devices → Products → Apps`, приёмник (`LuchReceive`, `LuchAudio`) — над `Proto`; правило `no-ui-in-engine` удалено, потому что AppKit в `LuchEngine` теперь официально (`NSApplication`, `NSScreen`).
- Обязательные прогоны: `swift build`, `swift test`, `bylaws lint`. На 2026-11-30: 371 тест (2 пропущено),
  0 падений, `bylaws lint --skip-tests` — 0 нарушений; то же гоняет `tests.yml`.

## 10. Порядок работ

| Фаза | Содержание | Гейт |
|---|---|---|
| 0 | Vendor import, baseline-сборка, `docs/upstream.md`, удаление мёртвой копии `Luch` | `swift build` зелёный на исходном языке |
| 1 | Протокол: `LuchProto` их, `LuchNet` на новых полях | зеркало с `luchd` работает |
| 2 | Swift 6: `Proto` → `Net` → `Media` → `Engine` | каждый модуль без `@unchecked`, кроме задокументированных точек |
| 3 | Приёмник: `LuchReceive`, `LuchAudio`, `PcmAudio`, `LuchViewer` — **отменена**: в `origin/main` всё это уже есть | — |
| 4 | UI: их меню-дерево + наши `Advanced`-пункты | на первом уровне нет технических настроек |
| 5 | Тесты, `bylaws`, CI, подпись | `swift test` + `bylaws lint` зелёные |
| 6 | Android-отправитель (вне спеки) | телефон → Mac |

Фаза 1 блокирует 2–5. Android — параллельно, зависит от фазы 1.

## 11. Критерии приёмки

1. `swift build` и `swift test` зелёные в режиме Swift 6; `@unchecked Sendable` — только у осознанных точек (AppKit-типы `LuchApp`, типы под замком).
2. `bylaws lint` — ноль нарушений или зафиксированный baseline с обоснованием.
3. Вручную проверены: приём с `luchd`, каст на DLNA-ТВ, каст на Chromecast, группа из двух ТВ, presenter view, latency lab, веб-приёмник, сопряжение, пробуждение ТВ.
4. На первом уровне меню — ни одной технической настройки; ошибки сформулированы одним словарём.
5. `.app` подписан стабильным сертификатом; права на экран переживают пересборку; без приватных API приложение стартует и работает.

## 12. Риски

Полный список — в `docs/luch-mac-full-integration-report.md` (раздел 4). Три, которые меняют план:

- Swift 6 на 130 файлах может занять больше оценки → фаза 2 режется по модулям, но не отменяется.
- Приватные API ломаются в новой macOS → фичи обязаны деградировать.
- Разрыв совместимости живёт до Android-фазы → зеркало с телефона стоит отдельно.

## 13. Открытые вопросы

1. **Судьба `SecureChannel`** — решён: `SecureChannel` не переносился, в дереве их `LuchWeb`.
2. **`LuchNowPlaying` и `CVirtualDisplay` в первую поставку** — сейчас план: включены, но с fallback. Если решим исключить, выигрываем 1–2 дня.
3. **Название и брендинг** — их `Luch.app` против нашей иконки/имени; в этой спеке не решается.
4. **`LuchViewer` как отдельный продукт** — он уже отдельный продукт в `origin/main` (`LuchViewer.app`, `Tools/make-viewer.sh`).
