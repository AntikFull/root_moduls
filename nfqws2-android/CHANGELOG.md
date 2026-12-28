# Changelog — nfqws2-android

## v1.6.0 (1600) — 2026-12-28

### Самостоятельный подбор и автодиагностика YouTube GGC в WebUI
- **Автообнаружение реального YouTube GGC-узла провайдера (`discover-ggc`) и автопроверка в `dpi-diagnose`**: автоматически запрашивает актуальный `rr*---sn-*.googlevideo.com` (`youtube.com/watch?v=jNQXAC9IVRw`) и имя кластера (`redirector.googlevideo.com/report_mapping`), кэширует в `state/last_yt_ggc` и добавляет GGC отдельной строкой (`"is_ggc":true`) в результаты `dpi-diagnose`.
- **Точечный подбор стратегии для любого домена (`probe-domain <domain> [--apply]`)**: работает прямо поверх режима `SMART`, не меняя `nfqws2.conf`. Автоматически определяет профиль (`smart_yt_ggc` для `googlevideo.com` с автопоиском GGC-узла или `smart_tls` для остальных доменов), защищён `probe.lock`, перебирает слоты `1..4`, выбирает самый быстрый рабочий вариант, закрепляет его в `domain_strategies.tsv` (со сбросом `cooln`) или аккуратно восстанавливает исходную строку вместе с `cooln`.
- **WebUI (`webroot/index.html`)**: добавлены блок найденного `YouTube GGC` с кнопкой **«Подобрать для GGC»**, поле ручного подбора домена + кнопка **«Подбор»**, кнопка **«Подбор»** прямо в каждой строке `smart_yt_ggc` / `smart_tls` в «Памяти доменов» и понятная таблица результатов `1..4` с `ms` и `dpi_class`.

## v1.5.1 (1501) — 2026-12-28

### Исправления по результатам живой проверки YouTube и DPI-диагностики
- **Выделенный профиль `smart_yt_ggc` для YouTube GGC (`*.googlevideo.com`)**: на российских узлах GGC (`85.249.244.13`) фейки блокируются ТСПУ, поэтому чистый `multidisorder:pos=1,sniext+1,midsld,endhost-1` перенесён в `strategy=1` (загрузка `0.15с` вместо таймаута). В резерве: `fake+multidisorder` (`#2`), `fake+multisplit` (`#3`), `multisplit` (`#4`).
- **Исправлен диапазон входящих пакетов для `circular_persist` в `SMART`**: добавлены `--in-range=-s10000 --payload=all` (TCP) и `--in-range=-n5 --out-range=-n12 --payload=all` (QUIC/UDP) перед `circular_persist`, а `:payload=...` и `--in-range=x0` перенесены на сами стратегии. Ранее `range_in=x0-x0` и `--payload=tls_client_hello` / `quic_initial` блокировали доставку входящих `RST`, `inseq > 4096` и `udp_in > 1`, из-за чего `standard_success_detector` и сброс `cooln` не срабатывали.
- **Уточнена классификация `dpi-diagnose`**: добавлены `tcp_ms` и `tls_ms`, разделены `tcp_timeout` (IP-блок / проблема маршрутизации до TCP connect), `sni_timeout` (DPI drop после TCP connect) и `http_timeout` (таймаут после TLS handshake).
- **WebUI и `nfqws2-control`**: добавлена поддержка `smart_yt_ggc` (`GGC #1..#4`) в статистике, списках `strat_lists` и ручном закреплении доменов.

## v1.5.0 (1500) — 2026-12-28

### Новые возможности и апстрим-модули
- **Добавлен `lua/rxdesync.lua`** (апстрим `bol-van/zapret2` PR #399): опциональный профиль `smart_rxdesync` для YouTube TCP/443 с сохранением TCP Window Scale и C-уровневым `cutoff=handshake` после TLS handshake (ключи `RXDESYNC=0`, `RXDESYNC_MODE=window_guard|zwp_split|observe`). По умолчанию выключен — нулевой расход RAM/CPU.
- **Добавлен `lua/quic-upgrade.lua`** (апстрим `nfqws/nfqws2-keenetic` v1.6.5): опциональная стратегия `quic_upgrade:strategy=4` в `smart_quic`, отправляющая синтетический QUIC v2 Initial перед первым пакетом QUIC v1 (ключ `QUIC_UPGRADE=0`).
- **Экспоненциальный cooldown backoff (`cooln`) в `circular_persist`** (`lua/nfqws2-custom.lua`, по схеме `d2-Project/nfqws2-android beb72bf2`): упавшие стратегии получают нарастающую паузу (`60с -> 120с -> 240с -> 480с -> 900с`), счётчик `cooln` сохраняется после истечения `cool` и сбрасывается только при подтверждённом успехе (`standard_success_detector`). Колонка 5 (`cooln`) в `domain_strategies.tsv` обратно совместима со старыми файлами.
- **Оптимизация GKI без `xt_connbytes` (`GKI_FASTPATH=1`)**: когда модуль ядра `xt_connbytes` отсутствует, `service.sh` пропускает пустые TCP ACK (`0..52B` IPv4 / `0..72B` IPv6, без `SYN`/`FIN`/`RST`/`PSH`) мимо `NFQUEUE` в `NFQWS2_POST`, `NFQWS2_PRE` и `NFQWS2_FWD` (автоматически отключается при `YOUTUBE_WSSIZE=1` или `RXDESYNC=1`, которым нужны ACK для `th_win`).
- **Безопасный резервный GID `5999` вместо `23333`**: `5999` находится в официальном диапазоне AOSP `AID_OEM_RESERVED_2` (`5000..5999`) и не пересекается с `AID_CACHE` (`20000..29999`).
- **Миграция `customize.sh` и WebUI**: автоматическая дозапись ключей `RXDESYNC`, `RXDESYNC_MODE`, `QUIC_UPGRADE`, `GKI_FASTPATH`; переключатели, бейджи `GKI fastpath` / `GID: 5999`, слот `QUIC #4` и отображение `backoff` в «Памяти доменов».

## v1.4.1 (1401) — 2026-12-28

### Исправления по результатам живой проверки на Android 17 (KernelSU-Next, arm64-v8a)
- **Исправлено имя payload для STUN**: `stun_binding_req` заменён на `stun` в `service.sh`, `strategies/strategy_9` и `strategies/strategy_11` (бинарник `nfqws2` завершался с `Invalid payload filter`).
- **Исправлен сброс прав `nfqws2`**: добавлен `--uid=0:23333` — процесс сохраняет доступ к `/data/adb/nfqws2/state/{auto.list,domain_strategies.tsv,strat_lists/*}` (вместо `UID=2147483647` / `Permission denied`) и одновременно работает под GID `23333` для байпаса петли в `NFQWS2_POST`.
- **Исправлены диапазоны портов UDP/TCP в `iptables -m multiport`**: дефисы `-` переводятся в двоеточия `:` (`590:600`, `3478:3481`, `19294:19344`, `50000:50100`). Ранее правило UDP молча отклонялось ядром, и в `NFQUEUE` попадал только TCP.
- **Исправлен запуск фонового `watch_loop`**: вынесен в `spawn_watch_loop()` (`setsid sh "$MODDIR/service.sh" _watch </dev/null >/dev/null 2>&1 &`). Теперь в `watch.pid` хранится реальный PID наблюдателя (переподчинён `PID 1`), а `start`/`restart` не висят на незакрытых дескрипторах.
- **Ускорен `kill_own_pids()` (перезапуск `49.35с -> 10.05с`)**: заменён медленный цикл с форком `cat` по всему `/proc/[0-9]*` на `pidof nfqws2` (с резервным встроенным `read -r`) и строгой проверкой `cmdline` на путь модуля.
- **Логирование ошибок старта**: вывод запуска `nfqws2` сохраняется в `logs/nfqws2-startup.log`, а причина ошибки попадает в `service.log` даже при `LOG_LEVEL=0`.

## v1.4.0 (1400) — 2026-12-28

### Постоянная память стратегий по доменам и списки по стратегиям
- Добавлена функция `circular_persist` в `lua/nfqws2-custom.lua` (апстримный `lua/zapret-auto.lua` остаётся чистым):
  - Запоминает выбранную стратегию каждого домена в `state/domain_strategies.tsv` (с сохранением между перезапусками и перезагрузками).
  - Использует `nld=2`, чтобы поддомены CDN (`rr1---sn-*.googlevideo.com` и др.) делили одну запись (`googlevideo.com`) — меньше RAM и мгновенный обход новых узлов CDN.
  - При переходе домена на другую стратегию (`1→2→3→4`) автоматически переносит домен в соответствующий файл `state/strat_lists/<профиль>_s<N>.list` и удаляет из старого.
  - Троттлинг записи (3 с при смене стратегии, 30 с для новых записей `strategy=1`, лимит 500 записей) бережёт флеш-память и CPU.
- В `service.sh` профили `smart_tls`, `smart_quic` и `smart_udp` переведены на `circular_persist` с `nld=2`; экспортируется `NFQWS2_STATE_DIR` и создаётся `state/strat_lists/`.
- В `bin/nfqws2-control` добавлены команды `get-domain-strategies`, `set-domain-strategy`, `remove-domain-strategy`, `clear-domain-strategies` и поле `domain_strategies_count` в `json-status`.

### Ручной глубокий подбор параметров (аналог zapret-checker.lua)
- Добавлена команда `deep-check` (запускается только вручную по кнопке в WebUI, не тратит батарею в фоне): прогоняет 8 принципиально разных техник (`multidisorder`, `multisplit+seqovl`, `badseq`, `ip_ttl`, `tcp_md5`, `tls_ext_split`, `wssize_fixer`, `fakedsplit`) и возвращает лучшую `CUSTOM`-строку.

### WebUI
- Во вкладке «Списки» добавлен чип «Память доменов» с живыми счётчиками по стратегиям (`TLS #1..#4`, `QUIC #1..#3`, `UDP #1..#2`), поиском, ручным переносом домена между стратегиями (`1/2/3/4`), сбросом отдельных записей и полной очисткой памяти.
- На главной добавлена метрика «Память доменов» и кнопка «Глубокий подбор» с применением победившей комбинации в `CUSTOM` в один клик.

## v1.3.0 (1300) — 2026-12-28

### Самовосстановление и энергоэффективность
- Энергосберегающий `watch_loop` с автоматическим самовосстановлением (`AUTO_FAILOVER=1`, `AUTO_FAILOVER_INTERVAL=180`, `AUTO_FAILOVER_COOLDOWN=600`):
  - Проверка доступности выполняется только при включённом экране (`dumpsys power`) — 0 лишних пробуждений в режиме сна/Doze.
  - При 2 подряд сбоях и наличии общего интернета служба сначала перезапускает `nfqws2`, затем при необходимости запускает автоподбор (`auto-select --apply`) и фиксирует переключение в `state/last_failover.txt`.
  - Cooldown защищает от разряда АКБ при полной аварии провайдера.
- Авторестарт при неожиданном падении процесса `nfqws2` (учитывает `desired_stopped`, `wifi_paused` и режим `DIRECT`).
- Защита `nfqws2` от Android Low Memory Killer (`oom_score_adj = -200`).
- Кэширование `mtime` `/data/system/packages.list` и `force_tcp_apps.list`: `pm list packages` больше не вызывается впустую каждую минуту.
- Безопасная команда `service.sh restart-core` для переключения стратегий без гонки с `watch_loop`.

### Диагностика ТСПУ, QUIC, автоподбор и Telegram WS
- Добавлена команда `dpi-diagnose` с классификацией блокировок (`ok`, `dns_fail`, `tls_mitm_or_alert`, `sni_timeout`, `tcp_rst`, `dpi_redirect`, `cf_403`, `http_other`) и нативной проверкой QUIC/UDP 443 (`curl --http3-only` или RFC 9000 v1 Initial через `python`).
- Добавлен автоподбор стратегии `auto-select [--apply]` (прогон `SMART` и `strategy_2..11` по `probe_hosts.list`, ранняя остановка при 100%).
- Добавлен опциональный профиль `TELEGRAM_WS=1` и список `lists/telegram_ws.list`.
- Добавлена реальная телеметрия в `json-status`: `uptime_sec`, `rss_kb`, счётчики пакетов/байт `NFQUEUE` (`nfq_pkts_out`/`nfq_bytes_out`/`nfq_pkts_in`/`nfq_bytes_in`), `last_failover`, `broad_user_domains`.
- Добавлены команды `exclude-from-auto`, `remove-from-auto` и `clean-broad-user`.

### Миграция и чистота проекта
- `customize.sh`: автоматическая дозапись новых ключей в существующий `/data/adb/nfqws2/nfqws2.conf` при обновлении, инициализация `telegram_ws.list` и предупреждение о широких доменах в старом `user.list`.
- Удалён неиспользуемый `webroot/api.sh` (WebUI работает напрямую через нативный мост KernelSU/APatch `window.ksu.exec`).

### WebUI
- Отображение `uptime_sec`, `RAM (RSS)`, счётчиков `NFQ OUT`/`NFQ IN`, баннеров `last_failover` и предупреждения о широких доменах (с кнопкой очистки в один клик).
- Кнопки «Диагностика ТСПУ + QUIC» и «Подобрать стратегию».
- Переключатели `TELEGRAM_WS` и `AUTO_FAILOVER`, настройки `AUTO_FAILOVER_INTERVAL` и `AUTO_FAILOVER_COOLDOWN`, исправленный `LOG_LEVEL` (`0`/`1`).
- Чип `telegram_ws`, живой поиск/фильтр в редакторе списков и интерактивные строки `auto.list` с кнопками «В exclude» и «Уд.».

## v1.2.0 (1200) — 2026-12-28

### Движок и Lua (апстрим bol-van/zapret2)
- Обновлены все 4 ABI-бинарника `nfqws2` (`android-arm64`, `android-arm`, `android-x86_64`, `android-x86`) с `v1.0.4` до сборки `bf03efeff` (декабрь 2026, LuaJIT 2.1): ускорение матчинга профилей (до 10x меньше CPU), фиксы L4 checksum (UDP), TCP window scale > 14, `wssize_fixer`, улучшенный `standard_success_detector`.
- Обновлены апстрим-скрипты `lua/zapret-lib.lua`, `lua/zapret-antidpi.lua`, `lua/zapret-auto.lua`.
- Самописные функции вынесены в отдельный `lua/nfqws2-custom.lua`:
  - `discord_voice_obfs`: исправлен баг `th_dport` -> `uh_dport`, проверка портов `19294-19344` / `50000-50100`, ограничение MTU (1420).
  - `quic_fake_initial`: использует корректный `blob`/fooling-параметры вместо случайного мусора.
  - `tls_ext_split`: реально учитывает параметр `split_ext=1` (`1,sniext+1,midsld`).

### Стратегии и профили (SMART / PRESET)
- Переход на `--template=excl` / `--template=hosts` и `--import=excl` / `--import=hosts`: исключения `exclude.list` и `ipset_exclude.list` теперь гарантированно применяются ко всем профилям (включая QUIC, UDP, Discord Voice и IP-профиль).
- Разделены профили в `SMART`: опциональный `smart_yt_wssize` (`YOUTUBE_WSSIZE=1`), `smart_tls` (один `circular` с `key=smart_tls`), `smart_http`, `smart_quic` (`udp_out=10:udp_in=1`, без нерабочего `retrans`/`nld=2`), `smart_voice`, `smart_udp` (расширенный `49152-65535` только при `UDP_GAME_FILTER=1`).
- Обновлены пресеты `strategy_1..10` и добавлен `strategy_11` (`ALT14_MULTI_ALL`). Исправлены `strategy_8` (вынесен отдельный QUIC-профиль) и `strategy_9` (вынесен отдельный Discord Voice UDP-профиль).
- Очищен `lists/user.list` от чрезмерно широких доменов (`google.com`, `gstatic.com`, `googleapis.com`, `googleusercontent.com`, `1e100.net`, `akamaized.net`, `cloudflare.com`, `fastly.net`).

### Скрипты, фаервол и надёжность
- `service.sh`: сборка аргументов построчно (без word splitting / globbing), раздельная проверка `xt_connbytes` для `iptables`/`ip6tables`, байпас `lo`/`tun+`/`wg+`/`ppp+` в `NFQWS2_FWD`, глобальный QUIC DROP в Hotspot только при `FORCE_TCP_HOTSPOT=1`, изолированный `kill_own_pids` (удалён `killall` в `unstick`), автопауза на доверенных Wi-Fi (`WIFI_DIRECT_AUTO=1` + `wifi_direct_ssids.list`), ротация логов в watch-цикле.
- `bin/nfqws2-lib.sh`: чистые shell/awk хелперы без `[[:space:]]` (совместимость с toybox 0.8.9), атомарная запись файлов, безопасное экранирование JSON и конфига.
- `bin/nfqws2-control`: исправлены `return 1` вне функций -> `exit 1`, валидированный и экранированный `json-status`, чанк-загрузка `upload-begin`/`upload-chunk`/`upload-commit-*` (обход `ARG_MAX`), `set-bool`/`set-config-key` с белыми списками, `clear-logs`, автообновление UID при сохранении `force_tcp_apps.list`, `test-connectivity` по `lists/probe_hosts.list` без `curl -k` и `ping`-fallback.
- `customize.sh`: выставление прав на `lua/*.lua` и создание `/data/adb/nfqws2/run`.
- Удалены мёртвые файлы `webroot/httpd.conf` и `lists/auto.list`.

### WebUI и API
- Полностью переработан `webroot/index.html`:
  - Исправлен вызов `ksu.exec(cmd, '{}', cbName)` под нативный 3-аргументный мост KernelSU/APatch (с fallback на 2-аргументный WebUI X и синхронный 1-аргументный).
  - Убран сброс форм при периодическом опросе (`dirty`-флаги, `inFlight`-блокировка, пауза при `document.hidden`).
  - Добавлена загрузка `NFQWS_ARGS_CUSTOM`, чанк-загрузка больших списков/конфига, `TextEncoder`/`TextDecoder` вместо `escape`/`unescape`, проверка ошибок на всех действиях, безопасные отступы `safe-area-inset`.
  - Добавлены переключатели всех новых опций, кнопки `unstick`, `refresh-uids`, `dry-run`, `clear-logs`, динамические подсказки для всех 8 списков.
- Обновлён `webroot/api.sh` (безопасный `urldecode` на `awk`, `MAX_BODY=524288`, корректный `Content-Type`, новые действия).

### Тесты
- Расширен `tests/run_tests.sh`: синтаксис, статические проверки, unit-тесты `nfqws2-lib.sh`, интеграционные тесты `nfqws2-control` (включая битый конфиг, chunked upload и path traversal), `service.sh dry-run` и проверка JS/моста `webroot/index.html`.
