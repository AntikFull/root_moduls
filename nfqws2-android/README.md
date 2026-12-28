# nfqws2-android

Системный root-модуль для Magisk, KernelSU, KernelSU Next и APatch на базе передового движка **nfqws2** (движок bolvan / zapret2).

Автор: [@eCubz](https://t.me/eCubz)  
Канал и сообщество: [t.me/module_ecubz](https://t.me/module_ecubz)

---

## 1. Основные возможности

- **Чистая архитектура Zero-Bloat:** Высокопроизводительное нативное ядро `nfqws2` без лишних VPN-туннелей (Warp/Amnezia), тяжелых фоновых демонов и комбайнов.
- **Встроенный WebUI Material 3 Expressive:** Полнофункциональная панель управления (статус, выбор стратегий, редакторы списков и конфига, проверка доступности сервисов, просмотр логов). Совместима с KernelSU, APatch, MMRL и Magisk WebUI.
- **Многостратегическая десинхронизация (SMART Multi-strategy):** Круговой перебор десинхронизаций Lua-функцией `circular` с переключением на резервные варианты при сбоях handshake. Пороги: `fails=2:time=180:retrans=3:nld=2` для профиля TCP и `fails=2:time=300:retrans=3:nld=2` для профиля UDP.
- **Готовые пресеты проверенных стратегий:** Каталог `strategies/` (YouTube 4K Disorder Combo, Discord Voice WebRTC, Cloudflare ECH, Padencap, Multisplit, Safe Split, Direct).
- **Автообучение доменов (Auto-learning):** Автоматическое выявление заблокированных ресурсов и запись их в `auto.list` без необходимости ручного заполнения списков.
- **Гибкие режимы хостлистов:** Режимы `AUTO` (user.list + auto.list), `LIST` (строго user.list) и `ALL` (все домены, кроме exclude.list).
- **Поддержка протоколов:**
  - HTTP / HTTPS / TLS (SNI fake, multisplit, hostfakesplit, http_methodeol)
  - QUIC / HTTP3 (fake quic_initial или принудительный перевод на TLS через FORCE_TCP, точечно по списку приложений)
  - UDP (WireGuard, STUN, Discord голос, MTProto)
- **Горячая перезагрузка (SIGHUP):** Применение изменений списков на лету через сигнал `kill -1 $PID` или кнопку в WebUI / Action Button без разрыва активных соединений.
- **Поддержка раздачи интернета:** Обработка трафика клиентов Hotspot, USB Tethering и Wi-Fi Direct.
- **Сохранение данных:** Пользовательские списки и конфиг хранятся в `/data/adb/nfqws2/` и сохраняются при обновлениях модуля.

---

## 2. Структура файлов и каталогов

- `/data/adb/nfqws2/nfqws2.conf` — основной конфигурационный файл
- `/data/adb/nfqws2/lists/user.list` — целевые домены для обхода
- `/data/adb/nfqws2/lists/exclude.list` — домены-исключения (белый список)
- `/data/adb/nfqws2/lists/ipset.list` — целевые IP-адреса и подсети
- `/data/adb/nfqws2/lists/ipset_exclude.list` — IP-исключения
- `/data/adb/nfqws2/lists/probe_hosts.list` — хосты для проверки доступности
- `/data/adb/nfqws2/lists/wifi_direct_ssids.list` — доверенные Wi-Fi сети (DIRECT)
- `/data/adb/nfqws2/lists/force_tcp_apps.list` — приложения, у которых сбрасывается QUIC при `FORCE_TCP="1"` (по умолчанию только клиент YouTube; пустой файл означает сброс QUIC для всей системы)
- `/data/adb/nfqws2/state/auto.list` — автоматически выученные заблокированные домены
- `/data/adb/nfqws2/state/nfqws2.pid` — PID работающего процесса
- `/data/adb/nfqws2/state/desired_stopped` — признак ручной остановки: пока файл существует, служба не поднимается при загрузке
- `/data/adb/nfqws2/state/sysctl.saved` — исходные значения параметров conntrack, возвращаются при остановке
- `/data/adb/nfqws2/state/uidwatch.pid` — PID фонового наблюдателя за UID приложений
- `/data/adb/nfqws2/state/force_tcp.uids` — последний известный набор UID для сброса QUIC
- `/data/adb/nfqws2/logs/nfqws2.log` — журнал службы (запуск, остановка, ошибки)
- `/data/adb/nfqws2/logs/nfqws2-debug.log` — отладка nfqws2, ведется только при `LOG_LEVEL="1"`
- `/data/adb/modules/nfqws2-android/strategies/` — профили режима PRESET, описание в `strategies/README.txt`
- `/data/adb/modules/nfqws2-android/blobs/` — образцы пакетов для собственных fake через `--blob=` в режиме CUSTOM

---

## 3. Управление через командную строку (CLI)

Контроллер модуля доступен через `bin/nfqws2-control`:

- Проверка статуса:
  ```sh
  su -c /data/adb/modules/nfqws2-android/bin/nfqws2-control status
  ```
- Статус в формате JSON (для интеграций):
  ```sh
  su -c /data/adb/modules/nfqws2-android/bin/nfqws2-control json-status
  ```
- Перезагрузка списков (SIGHUP):
  ```sh
  su -c /data/adb/modules/nfqws2-android/bin/nfqws2-control reload
  ```
- Перезапуск службы:
  ```sh
  su -c /data/adb/modules/nfqws2-android/bin/nfqws2-control restart
  ```
- Остановка службы:
  ```sh
  su -c /data/adb/modules/nfqws2-android/bin/nfqws2-control stop
  ```
- Запуск службы:
  ```sh
  su -c /data/adb/modules/nfqws2-android/bin/nfqws2-control start
  ```
- Очистка выученных доменов auto.list:
  ```sh
  su -c /data/adb/modules/nfqws2-android/bin/nfqws2-control clear-auto
  ```
- Тестирование доступности сервисов:
  ```sh
  su -c /data/adb/modules/nfqws2-android/bin/nfqws2-control test-connectivity
  ```
- Проверка собранной командной строки без запуска перехвата:
  ```sh
  su -c /data/adb/modules/nfqws2-android/bin/nfqws2-control dry-run
  ```
  Печатает аргументы и прогоняет их через `nfqws2 --dry-run`. Строка
  `command line parameters verified` и код возврата 0 означают, что стратегия
  из конфига разбирается движком.
- Перечень профилей режима PRESET в JSON:
  ```sh
  su -c /data/adb/modules/nfqws2-android/bin/nfqws2-control list-strategies
  ```
- Пересчет UID приложений из `force_tcp_apps.list` и пересборка правил сброса QUIC:
  ```sh
  su -c /data/adb/modules/nfqws2-android/bin/nfqws2-control refresh-uids
  ```
  Обычно не требуется: фоновый наблюдатель делает это сам раз в
  `FORCE_TCP_WATCH_INTERVAL` секунд.

---

## 4. Автозапуск и ручная остановка

Команда `stop` (кнопка в WebUI, Action Button или CLI) создает файл
`/data/adb/nfqws2/state/desired_stopped`. Пока он существует, `service.sh` при
загрузке устройства не запускает службу. Файл удаляется командой `start`.
Перезапуск (`restart`) и удаление модуля этот файл не создают.
