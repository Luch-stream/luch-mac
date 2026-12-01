# Типы полей контрольного протокола

Тип каждого поля взят из реализации, а не из имени: `luch-android` (Java `opt*`), `luch-linux/luchd` (Rust `as_*`), `luch-linux/macos` (Swift `as?`) и примеры JSON из самого `PROTOCOL.md`. При расхождении голосов поле остаётся `JSONValue`.

- ключей с типом: **223** (`Tools/key-types.json`)
- полей модели: **310** (пара «сообщение, поле», включая вложенные структуры)
- полей без типа (`JSONValue`): **0**

## Итог

- Типов сообщений: **51**
- Полей: **310** (включая вложенные структуры: `Tools/gen-protocol.py` печатает их число при генерации)
- Полей без типа: **0** — `JSONValue` в модели не осталось
- Вложенные структуры: `MediaSource`, `MediaSubtitle`, `MediaTrack(s)`, `MediaSel`, `PhotoItem`, `ReportItem`, `ReportDetails`, `StartVideoPayload`, `StartAudioPayload`, `StartGroup`, `StatsClock`, `StatsOut`, `Hardware`, `HardwareDisplay`, `HardwareDevice`, `Bench`, `Limits`, `WelcomeSync` — блоки `start.group`, `stats.clock/out` и `welcome.hw/bench/limits/sync` из прозы PROTOCOL.md 4k, 5
- Живая сверка с их Rust (`docs/PROTOCOL-LIVE.md`): 21 сообщение, 94 поля, **0 расхождений**

## Как решались спорные поля

- Удалены как артефакты каталога: `start.rate`, `media_state.audio`, `media_state.sub`, `reports.audio`, `error.pages` — `luchd` их не отправляет.
- Добавлены из живого прогона: `ready.codec` (`String`), `stats.thermal_headroom` (`Double`).
- Исправлены по живому: `ink.id` (`Int`).
- `input.accept` — список того, что этот отправитель умеет вводить (PROTOCOL.md 4i: `["touch","pointer",…]`), не `Bool`.
- `media_cmd.by` — секунды пропуска, могут быть отрицательными (PROTOCOL.md 4b), не слово `stop.by`; `volume.step` — `1|-1` (PROTOCOL.md 4d), не слово `pair.step`.
- Найдены типы массивов: `input.area` — `[Double]`, `input_request.devices` и `now_playing.can` — `[String]`.

## Правила

- Тип по паре (сообщение, поле): `ink.width` — `Double`, `start.width` — `Int`.
- `ping.n`/`pong.n` — `Int`; `pair_open.n` — `String` (hex-нонс).
- `stats.lost/dropped/shown_seq/video_hold_ms`, `probe.at/n`, `ready.video_port/audio_port` — `Int`.
- `media.rate`, `media_cmd.rate`, `media_state.rate`, `stats.*_ms`, `probe.gain` — `Double`.
