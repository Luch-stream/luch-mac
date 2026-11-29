# Типы полей контрольного протокола

Тип каждого поля взят из реализации, а не из имени: `luch-android` (Java `opt*`), `luch-linux/luchd` (Rust `as_*`), `luch-linux/macos` (Swift `as?`) и примеры JSON из самого `PROTOCOL.md`. При расхождении голосов поле остаётся `JSONValue`.

- ключей с установленным типом: **223**
- полей модели всего: **133**
- полей без доказанного типа (`JSONValue`): **16**

## Итог

- Типов сообщений: **51**
- Полей: **265** (включая вложенные структуры)
- Полей без типа: **0** — `JSONValue` в модели не осталось
- Вложенные структуры: `MediaSource`, `MediaSubtitle`, `MediaTrack(s)`, `MediaSel`, `PhotoItem`, `ReportItem`, `ReportDetails`, `StartVideoPayload`, `StartAudioPayload`
- Живая сверка с их Rust (`docs/PROTOCOL-LIVE.md`): 21 сообщение, 94 поля, **0 расхождений**

## Как решались спорные поля

- Удалены как артефакты каталога: `start.rate`, `media_state.audio`, `media_state.sub`, `reports.audio`, `error.pages` — `luchd` их не отправляет.
- Добавлены из живого прогона: `ready.codec` (`String`), `stats.thermal_headroom` (`Double`).
- Исправлены по живому: `input.accept` (`Bool`), `ink.id` (`Int`).
- Найдены типы массивов: `input.area` — `[Double]`, `input_request.devices` и `now_playing.can` — `[String]`.

## Правила

- Тип по паре (сообщение, поле): `ink.width` — `Double`, `start.width` — `Int`.
- `ping.n`/`pong.n` — `Int`; `pair_open.n` — `String` (hex-нонс).
- `stats.lost/dropped/shown_seq/video_hold_ms`, `probe.at/n`, `ready.video_port/audio_port` — `Int`.
- `media.rate`, `media_cmd.rate`, `media_state.rate`, `stats.*_ms`, `probe.gain` — `Double`.
