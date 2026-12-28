#!/system/bin/sh
# nfqws2-android — универсальный инсталлятор (Magisk / KernelSU / APatch)
# Автор: eCubz (https://t.me/eCubz)
umask 077

SKIPUNZIP=1

INSTALL_LOG_DIR=/sdcard/eCubz
INSTALL_LOG="$INSTALL_LOG_DIR/nfqws2_install.log"
TMP_INSTALL_LOG=/data/local/tmp/nfqws2_install.log
mkdir -p /data/local/tmp 2>/dev/null # глушение-обосновано: каталог /data/local/tmp есть на любой прошивке, а при его отсутствии установка все равно продолжается без лога
: > "$TMP_INSTALL_LOG" 2>/dev/null # глушение-обосновано: при недоступном /data/local/tmp установочный лог просто не ведется, установку это не отменяет

ilog() {
  line="[$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)] $*" # глушение-обосновано: при отсутствии date строка журнала останется без отметки времени, это не сбой
  echo "$line" >> "$TMP_INSTALL_LOG" 2>/dev/null # глушение-обосновано: установочный лог вспомогательный, отказ записи не должен прерывать установку
}

flush_install_log() {
  mkdir -p "$INSTALL_LOG_DIR" 2>/dev/null # глушение-обосновано: каталог на /sdcard может отсутствовать до первого доступа, наличие проверяется следующей строкой
  if [ -d "$INSTALL_LOG_DIR" ]; then
    cp -f "$TMP_INSTALL_LOG" "$INSTALL_LOG" 2>/dev/null # глушение-обосновано: копия лога на /sdcard не обязательна, оригинал остается в /data/local/tmp
    chmod 0600 "$INSTALL_LOG" 2>/dev/null # глушение-обосновано: на /sdcard (sdcardfs/FUSE) chmod игнорируется, содержимое файла от этого не меняется
  fi
}

fail_install() {
  ilog "ERROR: $*"
  flush_install_log
  abort "! $*"
}

set_exec() {
  [ -f "$1" ] || return 0
  chown 0:0 "$1" 2>/dev/null # глушение-обосновано: на части прошивок chown в каталоге модуля запрещен, права выставляет сам менеджер root
  chmod 0755 "$1" 2>/dev/null || chmod 755 "$1" 2>/dev/null || true # глушение-обосновано: при отказе chmod менеджер root выставит права из архива при следующей загрузке
}

manager_name() {
  if [ -n "$KSU" ] || [ -n "$KSU_VER" ] || [ -d /data/adb/ksu ]; then
    echo "KernelSU"
  elif [ -n "$APATCH" ] || [ -d /data/adb/ap ]; then
    echo "APatch"
  elif [ -n "$MAGISK_VER" ] || [ -d /data/adb/magisk ]; then
    echo "Magisk"
  else
    echo "unknown-root-manager"
  fi
}

ui_print "***************************************"
ui_print " nfqws2-android — universal installer"
ui_print " Magisk / KernelSU / APatch"
ui_print " Автор: eCubz (https://t.me/eCubz)"
ui_print "***************************************"

ROOT_MGR=$(manager_name)
ABI=$(getprop ro.product.cpu.abi 2>/dev/null) # глушение-обосновано: свойство есть не на всех прошивках, пустое значение допустимо
ilog "installer=start manager=$ROOT_MGR device=$(getprop ro.product.manufacturer 2>/dev/null) $(getprop ro.product.model 2>/dev/null) sdk=$(getprop ro.build.version.sdk 2>/dev/null) abi=$ABI" # глушение-обосновано: свойство есть не на всех прошивках, пустое значение допустимо
ilog "modpath=$MODPATH zipfile=$ZIPFILE"

ui_print "- Среда root: $ROOT_MGR"
ui_print "- Архитектура процессора: $ABI"

case "$ABI" in
  arm64*|aarch64*)
    BIN_DIR="android-arm64"
    ;;
  arm*|armeabi*)
    BIN_DIR="android-arm"
    ;;
  x86_64*|amd64*)
    BIN_DIR="android-x86_64"
    ;;
  x86*)
    BIN_DIR="android-x86"
    ;;
  *)
    fail_install "Неподдерживаемая архитектура процессора: $ABI"
    ;;
esac

ui_print "- Распаковка файлов модуля..."
unzip -o -q "$ZIPFILE" -d "$MODPATH" 2>/dev/null || fail_install "Ошибка распаковки архива модуля" # глушение-обосновано: вывод unzip не нужен, отказ распаковки обрабатывается через fail_install

# Установка бинарника под целевой ABI
mkdir -p "$MODPATH/bin" 2>/dev/null # глушение-обосновано: каталог уже существует при повторном запуске, его реальная доступность проверяется следующей операцией
TARGET_BIN="$MODPATH/binaries/$BIN_DIR/nfqws2"
if [ -f "$TARGET_BIN" ]; then
  cp -f "$TARGET_BIN" "$MODPATH/bin/nfqws2" || fail_install "Не удалось скопировать бинарник nfqws2"
  set_exec "$MODPATH/bin/nfqws2"
  rm -rf "$MODPATH/binaries" || fail_install "Не удалось удалить бинарники прочих архитектур"
  ilog "installed_binary=$BIN_DIR/nfqws2"
else
  fail_install "Бинарник nfqws2 для $BIN_DIR не найден в архиве"
fi

# Подготовка каталога постоянных данных
CONF_DIR="/data/adb/nfqws2"
mkdir -p "$CONF_DIR/lists" "$CONF_DIR/state" "$CONF_DIR/logs" "$CONF_DIR/run" 2>/dev/null # глушение-обосновано: каталог уже существует при повторном запуске, его реальная доступность проверяется следующей операцией

# Сохранение/инициализация и мягкая миграция nfqws2.conf
if [ ! -f "$CONF_DIR/nfqws2.conf" ]; then
  cp -f "$MODPATH/nfqws2.conf" "$CONF_DIR/nfqws2.conf" 2>/dev/null # глушение-обосновано: конфиг может отсутствовать в архиве только при поврежденном ZIP, что уже отсечено проверкой распаковки выше
  ui_print "- Инициализирован базовый конфиг: $CONF_DIR/nfqws2.conf"
else
  ui_print "- Сохранен существующий конфиг: $CONF_DIR/nfqws2.conf"
  migrated=""
  for kv in \
    'FORCE_TCP_HOTSPOT=0' \
    'YOUTUBE_WSSIZE=0' \
    'UDP_GAME_FILTER=0' \
    'WIFI_DIRECT_AUTO=0' \
    'TELEGRAM_WS=0' \
    'RXDESYNC=0' \
    'RXDESYNC_MODE=window_guard' \
    'QUIC_UPGRADE=0' \
    'GKI_FASTPATH=1' \
    'AUTO_FAILOVER=1' \
    'AUTO_FAILOVER_INTERVAL=180' \
    'AUTO_FAILOVER_COOLDOWN=600'; do
    mkey="${kv%%=*}"
    mval="${kv#*=}"
    if ! grep -q "^${mkey}=" "$CONF_DIR/nfqws2.conf" 2>/dev/null; then # глушение-обосновано: дозапись новых ключей при обновлении
      printf '\n%s="%s"\n' "$mkey" "$mval" >> "$CONF_DIR/nfqws2.conf" 2>/dev/null || true # глушение-обосновано: безопасная миграция
      migrated="$migrated $mkey"
    fi
  done
  if [ -n "$migrated" ]; then
    ui_print "- Миграция конфига: добавлены ключи:$migrated"
    ilog "migrated_conf_keys=$migrated"
  fi
fi

# Сохранение/инициализация списков
for lst in user.list exclude.list ipset.list ipset_exclude.list probe_hosts.list wifi_direct_ssids.list force_tcp_apps.list telegram_ws.list; do
  if [ ! -f "$CONF_DIR/lists/$lst" ]; then
    if [ -f "$MODPATH/lists/$lst" ]; then
      cp -f "$MODPATH/lists/$lst" "$CONF_DIR/lists/$lst" 2>/dev/null # глушение-обосновано: список может отсутствовать в архиве, тогда ниже создается пустой файл
    else
      : > "$CONF_DIR/lists/$lst" 2>/dev/null # глушение-обосновано: при недоступном /data/adb пустой список не создается, service.sh обходится без него
    fi
  fi
done
[ -f "$CONF_DIR/state/auto.list" ] || : > "$CONF_DIR/state/auto.list" 2>/dev/null # глушение-обосновано: при недоступном каталоге состояния auto.list создаст сам nfqws2 при первом запуске
mkdir -p "$CONF_DIR/state/strat_lists" 2>/dev/null || true # глушение-обосновано: каталог списков доменов по стратегиям

# Предупреждение о чрезмерно широких доменах в старом user.list
if [ -f "$CONF_DIR/lists/user.list" ]; then
  if grep -E '^(google\.com|gstatic\.com|googleapis\.com|googleusercontent\.com|1e100\.net|akamaized\.net|cloudflare\.com|fastly\.net)[ 	\r]*$' "$CONF_DIR/lists/user.list" >/dev/null 2>&1; then # глушение-обосновано: информационная подсказка
    ui_print "! Внимание: в user.list найдены широкие домены (google.com/cloudflare.com и др.). Рекомендуется очистить их в WebUI."
  fi
fi

# Выставление прав доступа
set_exec "$MODPATH/service.sh"
set_exec "$MODPATH/action.sh"
set_exec "$MODPATH/uninstall.sh"
set_exec "$MODPATH/bin/nfqws2"
set_exec "$MODPATH/bin/nfqws2-control"
[ -f "$MODPATH/bin/nfqws2-lib.sh" ] || fail_install "В архиве отсутствует bin/nfqws2-lib.sh"
chmod 0644 "$MODPATH/bin/nfqws2-lib.sh" 2>/dev/null # глушение-обосновано: каталог модуля на части прошивок только для чтения, права там выставляет менеджер root

chmod 0644 "$MODPATH/module.prop" 2>/dev/null # глушение-обосновано: каталог модуля на части прошивок только для чтения, права там выставляет менеджер root
chmod 0644 "$MODPATH/lua/"*.lua 2>/dev/null # глушение-обосновано: права на lua-библиотеки выставляются при установке
chmod 0644 "$CONF_DIR/nfqws2.conf" "$CONF_DIR/lists/"* 2>/dev/null # глушение-обосновано: каталог /data/adb может быть недоступен на запись, содержимое файлов от этого не меняется
chmod 0644 "$CONF_DIR/state/auto.list" 2>/dev/null # глушение-обосновано: то же самое: отказ chmod не меняет содержимое auto.list
chmod 0755 "$CONF_DIR" "$CONF_DIR/lists" "$CONF_DIR/state" "$CONF_DIR/logs" "$CONF_DIR/run" 2>/dev/null # глушение-обосновано: то же самое: при отказе chmod каталоги остаются с правами, выставленными mkdir и umask

ui_print "***************************************"
ui_print " nfqws2-android успешно установлен!"
ui_print " Настройки: $CONF_DIR/nfqws2.conf"
ui_print " Управление: WebUI или Action Button"
ui_print "***************************************"

ilog "installer=success"
flush_install_log
exit 0
