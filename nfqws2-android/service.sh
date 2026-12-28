#!/system/bin/sh
# service.sh — основной сервис модуля nfqws2-android (Magisk / KernelSU / APatch)
# Архитектура: bol-van/zapret2 (bf03efeff), шаблоны --template/--import,
# изолированное управление процессом без killall.

MODDIR="${NFQWS2_MOD_DIR:-${0%/*}}"
[ -d "$MODDIR" ] || MODDIR="/data/adb/modules/nfqws2-android"
DATADIR="${NFQWS2_ROOT_DIR:-/data/adb/nfqws2}"
RUNDIR="$DATADIR/run"
LOGDIR="$DATADIR/logs"
LISTDIR="$DATADIR/lists"
STATEDIR="$DATADIR/state"
STRATDIR="$MODDIR/strategies"
LUADIR="$MODDIR/lua"
BLOBDIR="$MODDIR/blobs"
CONFFILE="$DATADIR/nfqws2.conf"
PIDFILE="$RUNDIR/nfqws2.pid"
WATCH_PIDFILE="$RUNDIR/watch.pid"
DESIRED_STOPPED_FILE="$STATEDIR/desired_stopped"
WIFI_PAUSED_FILE="$STATEDIR/wifi_paused"
LAST_ARGS_FILE="$RUNDIR/last_args.txt"
SYSCTL_BAK_FILE="$RUNDIR/sysctl.bak"
UID_CACHE_FILE="$RUNDIR/force_tcp_uids.txt"
LOGFILE="$LOGDIR/service.log"
DEBUG_LOG="$LOGDIR/nfqws2-debug.log"

[ -f "$MODDIR/bin/nfqws2-lib.sh" ] && . "$MODDIR/bin/nfqws2-lib.sh"

# Резервные определения, если библиотека недоступна
if ! command -v trim_ws >/dev/null 2>&1; then
  trim_ws() { printf '%s' "$1"; }
fi
if ! command -v list_count >/dev/null 2>&1; then
  list_count() { [ -f "$1" ] && awk '/^[ \t\r]*$/{next}/^[ \t\r]*#/{next}{n++}END{print n+0}' "$1" 2>/dev/null || printf '0'; } # глушение-обосновано: резервная реализация
fi
if ! command -v num_or >/dev/null 2>&1; then
  num_or() { case "$1" in ''|*[!0-9]*) printf '%s' "$2" ;; *) printf '%s' "$1" ;; esac; }
fi

mkdir -p "$RUNDIR" "$LOGDIR" "$STATEDIR" "$STATEDIR/strat_lists" 2>/dev/null || true # глушение-обосновано: каталоги могут уже существовать

# Имена цепочек Netfilter
CH_POST="NFQWS2_POST"
CH_PRE="NFQWS2_PRE"
CH_FWD="NFQWS2_FWD"
CH_QUIC="NFQWS2_QUIC"
# 5999 входит в официальный диапазон AOSP AID_OEM_RESERVED_2 (5000..5999)
# и не пересекается с AID_CACHE (20000..29999), где находился прежний 23333.
CH_BYPASS_GID="5999"
MARK_PROCESSED="0x40000000/0x40000000"

# ==============================================================================
# Логирование и ротация
# ==============================================================================
rotate_log_if_needed() {
  local f="$1"
  local max_kb
  max_kb=$(num_or "$LOG_MAX_KB" 512)
  [ "$max_kb" -lt 32 ] && max_kb=32
  [ -f "$f" ] || return 0
  local sz_kb
  sz_kb=$(wc -c < "$f" 2>/dev/null | awk '{print int(($1+1023)/1024)}') # глушение-обосновано: файл может быть удален параллельно
  sz_kb=$(num_or "$sz_kb" 0)
  if [ "$sz_kb" -ge "$max_kb" ]; then
    mv -f "$f" "${f}.1" 2>/dev/null || : > "$f" # глушение-обосновано: резервный сброс при отказе mv
    : > "$f"
  fi
}

log_msg() {
  local ts
  ts=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || printf 'now') # глушение-обосновано: дата может отсутствовать в минимальном окружении
  rotate_log_if_needed "$LOGFILE"
  printf '[%s] %s\n' "$ts" "$1" >> "$LOGFILE" 2>/dev/null || true # глушение-обосновано: запись в журнал не должна прерывать службу
}

# ==============================================================================
# Загрузка конфигурации
# ==============================================================================
load_config() {
  # Значения по умолчанию
  STRATEGY_MODE="SMART"
  SELECTED_STRATEGY="strategy_8"
  HOSTLIST_MODE="AUTO"
  HOSTLIST_AUTO_FAIL_THRESHOLD="3"
  HOSTLIST_AUTO_FAIL_TIME="60"
  FORCE_TCP="1"
  FORCE_TCP_HOTSPOT="0"
  FORCE_TCP_WATCH_INTERVAL="60"
  YOUTUBE_WSSIZE="0"
  UDP_GAME_FILTER="0"
  WIFI_DIRECT_AUTO="0"
  TELEGRAM_WS="0"
  RXDESYNC="0"
  RXDESYNC_MODE="window_guard"
  QUIC_UPGRADE="0"
  GKI_FASTPATH="1"
  AUTO_FAILOVER="1"
  AUTO_FAILOVER_INTERVAL="180"
  AUTO_FAILOVER_COOLDOWN="600"
  ENABLE_HOTSPOT="1"
  IPV6_ENABLED="1"
  NFQUEUE_NUM="300"
  TCP_PORTS="80,443,1984,2053,2083,2087,2096,5222,8443"
  UDP_PORTS="443,590-600,1400,3478-3481,5349,19294-19344,50000-50100"
  NFQWS_ARGS_CUSTOM=""
  LOG_LEVEL="0"
  LOG_MAX_KB="512"

  if [ -f "$CONFFILE" ]; then
    # Безопасное подключение конфига
    . "$CONFFILE" 2>/dev/null || log_msg "ОШИБКА: не удалось прочитать $CONFFILE, используются значения по умолчанию" # глушение-обосновано: ошибка логируется
  fi

  case "$STRATEGY_MODE" in SMART|PRESET|CUSTOM) ;; *) STRATEGY_MODE="SMART" ;; esac
  case "$HOSTLIST_MODE" in AUTO|LIST|ALL) ;; *) HOSTLIST_MODE="AUTO" ;; esac
  case "$FORCE_TCP" in 0|1) ;; *) FORCE_TCP="1" ;; esac
  case "$FORCE_TCP_HOTSPOT" in 0|1) ;; *) FORCE_TCP_HOTSPOT="0" ;; esac
  case "$YOUTUBE_WSSIZE" in 0|1) ;; *) YOUTUBE_WSSIZE="0" ;; esac
  case "$UDP_GAME_FILTER" in 0|1) ;; *) UDP_GAME_FILTER="0" ;; esac
  case "$WIFI_DIRECT_AUTO" in 0|1) ;; *) WIFI_DIRECT_AUTO="0" ;; esac
  case "$TELEGRAM_WS" in 0|1) ;; *) TELEGRAM_WS="0" ;; esac
  case "$RXDESYNC" in 0|1) ;; *) RXDESYNC="0" ;; esac
  case "$RXDESYNC_MODE" in window_guard|zwp_split|observe) ;; *) RXDESYNC_MODE="window_guard" ;; esac
  case "$QUIC_UPGRADE" in 0|1) ;; *) QUIC_UPGRADE="0" ;; esac
  case "$GKI_FASTPATH" in 0|1) ;; *) GKI_FASTPATH="1" ;; esac
  case "$AUTO_FAILOVER" in 0|1) ;; *) AUTO_FAILOVER="1" ;; esac
  case "$ENABLE_HOTSPOT" in 0|1) ;; *) ENABLE_HOTSPOT="1" ;; esac
  case "$IPV6_ENABLED" in 0|1) ;; *) IPV6_ENABLED="1" ;; esac
  case "$LOG_LEVEL" in 0|1) ;; *) LOG_LEVEL="0" ;; esac

  HOSTLIST_AUTO_FAIL_THRESHOLD=$(num_or "$HOSTLIST_AUTO_FAIL_THRESHOLD" 3)
  [ "$HOSTLIST_AUTO_FAIL_THRESHOLD" -lt 1 ] && HOSTLIST_AUTO_FAIL_THRESHOLD=1
  HOSTLIST_AUTO_FAIL_TIME=$(num_or "$HOSTLIST_AUTO_FAIL_TIME" 60)
  [ "$HOSTLIST_AUTO_FAIL_TIME" -lt 10 ] && HOSTLIST_AUTO_FAIL_TIME=10
  FORCE_TCP_WATCH_INTERVAL=$(num_or "$FORCE_TCP_WATCH_INTERVAL" 60)
  [ "$FORCE_TCP_WATCH_INTERVAL" -lt 10 ] && FORCE_TCP_WATCH_INTERVAL=10
  AUTO_FAILOVER_INTERVAL=$(num_or "$AUTO_FAILOVER_INTERVAL" 180)
  [ "$AUTO_FAILOVER_INTERVAL" -lt 60 ] && AUTO_FAILOVER_INTERVAL=60
  AUTO_FAILOVER_COOLDOWN=$(num_or "$AUTO_FAILOVER_COOLDOWN" 600)
  [ "$AUTO_FAILOVER_COOLDOWN" -lt 120 ] && AUTO_FAILOVER_COOLDOWN=120
  NFQUEUE_NUM=$(num_or "$NFQUEUE_NUM" 300)
  [ "$NFQUEUE_NUM" -gt 65535 ] && NFQUEUE_NUM=300
  LOG_MAX_KB=$(num_or "$LOG_MAX_KB" 512)
  [ "$LOG_MAX_KB" -lt 32 ] && LOG_MAX_KB=32
  [ -z "$TCP_PORTS" ] && TCP_PORTS="80,443,1984,2053,2083,2087,2096,5222,8443"
  [ -z "$UDP_PORTS" ] && UDP_PORTS="443,590-600,1400,3478-3481,5349,19294-19344,50000-50100"
  # Санитизация имени пресета (без ../ и спецсимволов)
  case "$SELECTED_STRATEGY" in
    strategy_[0-9]|strategy_[0-9][0-9]) ;;
    *) SELECTED_STRATEGY="strategy_8" ;;
  esac
}

# ==============================================================================
# Выбор бинарника по архитектуре
# ==============================================================================
detect_abi_bin() {
  if [ -n "$NFQWS2_BIN_OVERRIDE" ] && [ -x "$NFQWS2_BIN_OVERRIDE" ]; then
    printf '%s' "$NFQWS2_BIN_OVERRIDE"
    return 0
  fi
  if [ -x "$MODDIR/bin/nfqws2" ]; then
    printf '%s' "$MODDIR/bin/nfqws2"
    return 0
  fi
  if [ -f "$MODDIR/bin/nfqws2" ]; then
    chmod 0755 "$MODDIR/bin/nfqws2" 2>/dev/null || true # глушение-обосновано: попытка восстановить бит исполнения
    [ -x "$MODDIR/bin/nfqws2" ] && { printf '%s' "$MODDIR/bin/nfqws2"; return 0; }
  fi
  local abi=""
  if command -v getprop >/dev/null 2>&1; then
    abi=$(getprop ro.product.cpu.abi 2>/dev/null) # глушение-обосновано: getprop отсутствует на не-Android хостах
  fi
  [ -z "$abi" ] && abi=$(uname -m 2>/dev/null) # глушение-обосновано: запасное определение архитектуры
  local sub=""
  case "$abi" in
    arm64-v8a|aarch64*) sub="android-arm64" ;;
    armeabi-v7a|armeabi|armv7*|arm*) sub="android-arm" ;;
    x86_64|amd64) sub="android-x86_64" ;;
    x86|i686|i386) sub="android-x86" ;;
    *) sub="android-arm64" ;;
  esac
  local bin="$MODDIR/binaries/$sub/nfqws2"
  if [ ! -x "$bin" ] && [ -f "$bin" ]; then
    chmod 0755 "$bin" 2>/dev/null || true # глушение-обосновано: попытка восстановить бит исполнения
  fi
  printf '%s' "$bin"
}

# ==============================================================================
# Изолированное управление процессом nfqws2 (БЕЗ killall)
# ==============================================================================
is_running() {
  is_nfqws_pid "$PIDFILE"
}

kill_own_pids() {
  local pid="" comm="" cmd=""
  if [ -f "$PIDFILE" ]; then
    pid=$(cat "$PIDFILE" 2>/dev/null) # глушение-обосновано: pidfile мог исчезнуть
    case "$pid" in ''|0|*[!0-9]*) pid="" ;; esac
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then # глушение-обосновано: процесс мог уже завершиться
      comm=$(cat "/proc/$pid/comm" 2>/dev/null) # глушение-обосновано: гонка завершения процесса
      if [ "$comm" = "nfqws2" ]; then
        kill -TERM "$pid" 2>/dev/null || true # глушение-обосновано: процесс мог завершиться до сигнала
        local i=0
        while [ "$i" -lt 15 ] && kill -0 "$pid" 2>/dev/null; do # глушение-обосновано: опрос завершения
          sleep 0.1 2>/dev/null || sleep 1 # глушение-обосновано: toybox/старый sleep без дробей
          i=$((i + 1))
        done
        if kill -0 "$pid" 2>/dev/null; then # глушение-обосновано: проверка перед SIGKILL
          kill -KILL "$pid" 2>/dev/null || true # глушение-обосновано: добиваем только свой PID
        fi
      fi
    fi
    rm -f "$PIDFILE" 2>/dev/null || true # глушение-обосновано: очистка pidfile
  fi

  # Дополнительно завершаем осиротевшие процессы, запущенные именно с нашим путем модуля
  local cand_pids="" d p
  if command -v pidof >/dev/null 2>&1; then
    cand_pids=$(pidof nfqws2 2>/dev/null || printf '') # глушение-обосновано: быстрый поиск вместо обхода /proc (43с -> 0.01с)
  else
    for d in /proc/[0-9]*; do
      [ -r "$d/comm" ] || continue
      read -r comm < "$d/comm" 2>/dev/null || continue # глушение-обосновано: встроенный read без форка
      [ "$comm" = "nfqws2" ] && cand_pids="$cand_pids ${d#/proc/}"
    done
  fi
  for p in $cand_pids; do
    [ "$p" = "$$" ] && continue
    [ -r "/proc/$p/cmdline" ] || continue
    cmd=$(tr '\000' ' ' < "/proc/$p/cmdline" 2>/dev/null) || continue # глушение-обосновано: чтение cmdline может отказать при гонке
    case "$cmd" in
      *"$MODDIR"*|*"$LUADIR"*)
        kill -TERM "$p" 2>/dev/null || true # глушение-обосновано: добиваем только свой экземпляр
        sleep 0.2 2>/dev/null || sleep 1 # глушение-обосновано: ожидание завершения
        kill -0 "$p" 2>/dev/null && kill -KILL "$p" 2>/dev/null || true # глушение-обосновано: добивание зависшего своего процесса
        ;;
    esac
  done
}

stop_watch_loop() {
  if [ -f "$WATCH_PIDFILE" ]; then
    local wpid
    wpid=$(cat "$WATCH_PIDFILE" 2>/dev/null) # глушение-обосновано: pidfile мог исчезнуть
    case "$wpid" in ''|0|*[!0-9]*) wpid="" ;; esac
    if [ -n "$wpid" ] && [ "$wpid" != "$$" ]; then
      kill -TERM "$wpid" 2>/dev/null || true # глушение-обосновано: наблюдатель мог уже завершиться
    fi
    rm -f "$WATCH_PIDFILE" 2>/dev/null || true # глушение-обосновано: очистка pidfile наблюдателя
  fi
}

# ==============================================================================
# Системные настройки (sysctl) с сохранением и восстановлением
# ==============================================================================
system_config_apply() {
  [ -w /proc/sys/net/netfilter/nf_conntrack_tcp_be_liberal ] || return 0
  if [ ! -f "$SYSCTL_BAK_FILE" ]; then
    local cur_lib cur_ipf cur_ip6f
    cur_lib=$(cat /proc/sys/net/netfilter/nf_conntrack_tcp_be_liberal 2>/dev/null || printf '') # глушение-обосновано: параметр может отсутствовать в ядре
    cur_ipf=$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || printf '') # глушение-обосновано: параметр может отсутствовать
    cur_ip6f=$(cat /proc/sys/net/ipv6/conf/all/forwarding 2>/dev/null || printf '') # глушение-обосновано: IPv6 может быть выключен в ядре
    {
      [ -n "$cur_lib" ] && printf 'be_liberal=%s\n' "$cur_lib"
      [ -n "$cur_ipf" ] && printf 'ip_forward=%s\n' "$cur_ipf"
      [ -n "$cur_ip6f" ] && printf 'ip6_forward=%s\n' "$cur_ip6f"
    } > "$SYSCTL_BAK_FILE" 2>/dev/null || true # глушение-обосновано: резервное сохранение
  fi
  echo 1 > /proc/sys/net/netfilter/nf_conntrack_tcp_be_liberal 2>/dev/null || true # глушение-обосновано: зависит от ядра
  if [ "$ENABLE_HOTSPOT" = "1" ]; then
    echo 1 > /proc/sys/net/ipv4/ip_forward 2>/dev/null || true # глушение-обосновано: зависит от ядра
    [ "$IPV6_ENABLED" = "1" ] && echo 1 > /proc/sys/net/ipv6/conf/all/forwarding 2>/dev/null || true # глушение-обосновано: зависит от ядра
  fi
}

system_config_restore() {
  [ -f "$SYSCTL_BAK_FILE" ] || return 0
  local k v
  while IFS='=' read -r k v || [ -n "$k" ]; do
    case "$k" in
      be_liberal)
        [ -n "$v" ] && echo "$v" > /proc/sys/net/netfilter/nf_conntrack_tcp_be_liberal 2>/dev/null || true # глушение-обосновано: восстановление sysctl
        ;;
      ip_forward)
        [ -n "$v" ] && echo "$v" > /proc/sys/net/ipv4/ip_forward 2>/dev/null || true # глушение-обосновано: восстановление sysctl
        ;;
      ip6_forward)
        [ -n "$v" ] && echo "$v" > /proc/sys/net/ipv6/conf/all/forwarding 2>/dev/null || true # глушение-обосновано: восстановление sysctl
        ;;
    esac
  done < "$SYSCTL_BAK_FILE"
  rm -f "$SYSCTL_BAK_FILE" 2>/dev/null || true # глушение-обосновано: очистка бэкапа после восстановления
}

# ==============================================================================
# Сборка аргументов nfqws2 (1 аргумент на строку — БЕЗ word splitting!)
# ==============================================================================
emit_arg() {
  printf '%s\n' "$1" >> "$ARGS_OUT_FILE"
}

emit_blob_if_exists() {
  local name="$1"
  local file="$BLOBDIR/$2"
  if [ -f "$file" ]; then
    emit_arg "--blob=${name}:@${file}"
  fi
}

# Разбор строки CUSTOM без globbing (set -f) с учетом одинарных/двойных кавычек
emit_custom_tokens() {
  local str="$1"
  [ -z "$str" ] && return 0
  local out="$ARGS_OUT_FILE"
  awk -v s="$str" 'BEGIN {
    n = length(s)
    i = 1
    tok = ""
    in_tok = 0
    q = ""
    while (i <= n) {
      c = substr(s, i, 1)
      if (q != "") {
        if (c == q) {
          q = ""
        } else if (q == "\"" && c == "\\" && i < n) {
          i++
          tok = tok substr(s, i, 1)
        } else {
          tok = tok c
        }
      } else {
        if (c == " " || c == "\t" || c == "\r" || c == "\n") {
          if (in_tok) {
            print tok
            tok = ""
            in_tok = 0
          }
        } else if (c == "\"" || c == "'"'"'") {
          q = c
          in_tok = 1
        } else if (c == "\\" && i < n) {
          i++
          tok = tok substr(s, i, 1)
          in_tok = 1
        } else {
          tok = tok c
          in_tok = 1
        }
      }
      i++
    }
    if (in_tok) print tok
  }' >> "$out"
}

# Подстановка {TCP_PORTS}, {UDP_PORTS}, @blobs/
subst_strat_line() {
  local line="$1"
  line=$(awk -v s="$line" -v tcp="$TCP_PORTS" -v udp="$UDP_PORTS" -v bd="$BLOBDIR" 'BEGIN {
    gsub(/\{TCP_PORTS\}/, tcp, s)
    gsub(/\{UDP_PORTS\}/, udp, s)
    gsub(/@blobs\//, "@" bd "/", s)
    print s
  }')
  printf '%s' "$line"
}

# Определение, нужен ли в профиле шаблон hosts (с autohostlist) или excl (только исключения)
emit_profile_with_import() {
  local has_import="$1"
  local has_ipset="$2"
  local is_udp_only="$3"
  local is_quic="$4"
  local pfile="$5"

  [ -s "$pfile" ] || return 0
  if [ "$has_import" -eq 0 ]; then
    if [ "$has_ipset" -eq 1 ]; then
      [ "$HAS_EXCL_TPL" -eq 1 ] && emit_arg "--import=excl"
    elif [ "$is_udp_only" -eq 1 ] && [ "$is_quic" -eq 0 ]; then
      [ "$HAS_EXCL_TPL" -eq 1 ] && emit_arg "--import=excl"
    else
      if [ "$HAS_HOSTS_TPL" -eq 1 ]; then
        emit_arg "--import=hosts"
      elif [ "$HAS_EXCL_TPL" -eq 1 ]; then
        emit_arg "--import=excl"
      fi
    fi
  fi
  cat "$pfile" >> "$ARGS_OUT_FILE"
}

# Сборка профилей из файла стратегии с автоматическим --import в КАЖДЫЙ профиль
emit_preset_strategy() {
  local strat_file="$1"
  [ -f "$strat_file" ] || { log_msg "ОШИБКА: стратегия $strat_file не найдена"; return 1; }

  local prof_tmp="$RUNDIR/prof.$$.tmp"
  : > "$prof_tmp"
  local has_import=0 has_ipset=0 is_udp=0 is_quic=0 has_tcp=0 prof_idx=0
  local line trimmed expanded

  flush_profile() {
    if [ -s "$prof_tmp" ]; then
      if [ "$prof_idx" -gt 0 ]; then
        emit_arg "--new"
      fi
      # Если в первом профиле не заданы фильтры вообще — добавляем безопасные значения по умолчанию
      if [ "$prof_idx" -eq 0 ] && [ "$has_tcp" -eq 0 ] && [ "$is_udp" -eq 0 ] && [ "$has_ipset" -eq 0 ]; then
        local def_tmp="$RUNDIR/def.$$.tmp"
        {
          printf '%s\n' "--filter-tcp=$TCP_PORTS"
          printf '%s\n' "--filter-l7=tls,http"
          printf '%s\n' "--out-range=-d10"
          cat "$prof_tmp"
        } > "$def_tmp"
        mv -f "$def_tmp" "$prof_tmp"
      fi
      emit_profile_with_import "$has_import" "$has_ipset" "$is_udp" "$is_quic" "$prof_tmp"
      prof_idx=$((prof_idx + 1))
    fi
    : > "$prof_tmp"
    has_import=0; has_ipset=0; is_udp=0; is_quic=0; has_tcp=0
  }

  local tok_file="$RUNDIR/tok.$$.tmp"
  : > "$tok_file"
  while IFS= read -r line || [ -n "$line" ]; do
    trimmed=$(trim_ws "$line")
    case "$trimmed" in ''|'#'*) continue ;; esac
    expanded=$(subst_strat_line "$trimmed")
    # Разбиваем строку на аргументы (на случай нескольких флагов в одной строке)
    local saved_out="$ARGS_OUT_FILE"
    ARGS_OUT_FILE="$tok_file"
    emit_custom_tokens "$expanded"
    ARGS_OUT_FILE="$saved_out"
  done < "$strat_file"

  while IFS= read -r line || [ -n "$line" ]; do
    [ -z "$line" ] && continue
    case "$line" in
      --new)
        flush_profile
        ;;
      --import=*)
        has_import=1
        printf '%s\n' "$line" >> "$prof_tmp"
        ;;
      --ipset=*)
        has_ipset=1
        printf '%s\n' "$line" >> "$prof_tmp"
        ;;
      --filter-tcp=*)
        has_tcp=1
        printf '%s\n' "$line" >> "$prof_tmp"
        ;;
      --filter-udp=*)
        is_udp=1
        printf '%s\n' "$line" >> "$prof_tmp"
        ;;
      --filter-l7=*quic*|*quic_initial*)
        is_quic=1
        printf '%s\n' "$line" >> "$prof_tmp"
        ;;
      *)
        printf '%s\n' "$line" >> "$prof_tmp"
        ;;
    esac
  done < "$tok_file"
  flush_profile
  rm -f "$prof_tmp" "$tok_file" 2>/dev/null || true # глушение-обосновано: очистка временных файлов
  return 0
}

is_direct_strategy() {
  local strat_file="$1"
  [ -f "$strat_file" ] || return 1
  grep -Eq '^#[[:space:]]*MODE=DIRECT([[:space:]]|$)' "$strat_file" 2>/dev/null && return 0 # глушение-обосновано: проверяется только заголовок
  grep -Eq '^#[ 	]*MODE=DIRECT([ 	]*)$' "$strat_file" 2>/dev/null && return 0 # глушение-обосновано: резерв без [[:space:]] для toybox
  return 1
}

assemble_nfqws_args_file() {
  ARGS_OUT_FILE="$1"
  local mode_daemon="$2"
  : > "$ARGS_OUT_FILE"

  # Проверка режима DIRECT в PRESET
  if [ "$STRATEGY_MODE" = "PRESET" ]; then
    local sf="$STRATDIR/$SELECTED_STRATEGY"
    if is_direct_strategy "$sf"; then
      return 2
    fi
  fi

  # Базовые параметры ядра
  emit_arg "--qnum=$NFQUEUE_NUM"
  if [ "$mode_daemon" = "1" ]; then
    emit_arg "--daemon"
    emit_arg "--pidfile=$PIDFILE"
  fi
  emit_arg "--uid=0:$CH_BYPASS_GID"
  emit_arg "--fwmark=0x40000000"

  # Отладка
  if [ "$LOG_LEVEL" = "1" ]; then
    rotate_log_if_needed "$DEBUG_LOG"
    emit_arg "--debug=@$DEBUG_LOG"
  else
    emit_arg "--debug=0"
  fi

  # Подключение Lua-библиотек (чистый апстрим + опциональные модули)
  emit_arg "--lua-init=@$LUADIR/zapret-lib.lua"
  emit_arg "--lua-init=@$LUADIR/zapret-antidpi.lua"
  emit_arg "--lua-init=@$LUADIR/zapret-auto.lua"
  if [ -f "$LUADIR/nfqws2-custom.lua" ]; then
    emit_arg "--lua-init=@$LUADIR/nfqws2-custom.lua"
  fi
  local load_rx=0 load_qu=0
  [ "$RXDESYNC" = "1" ] && load_rx=1
  [ "$QUIC_UPGRADE" = "1" ] && load_qu=1
  if [ "$STRATEGY_MODE" = "CUSTOM" ]; then
    case "$NFQWS_ARGS_CUSTOM" in *rxdesync*) load_rx=1 ;; esac
    case "$NFQWS_ARGS_CUSTOM" in *quic_upgrade*) load_qu=1 ;; esac
  fi
  if [ "$load_rx" -eq 1 ] && [ -f "$LUADIR/rxdesync.lua" ]; then
    emit_arg "--lua-init=@$LUADIR/rxdesync.lua"
  fi
  if [ "$load_qu" -eq 1 ] && [ -f "$LUADIR/quic-upgrade.lua" ]; then
    emit_arg "--lua-init=@$LUADIR/quic-upgrade.lua"
  fi

  # Глобальные блобы из blobs/
  emit_blob_if_exists "tls_google" "tls_clienthello_www_google_com.bin"
  emit_blob_if_exists "tls_vk" "tls_clienthello_vk_com.bin"
  emit_blob_if_exists "tls_sber" "tls_clienthello_sberbank_ru.bin"
  emit_blob_if_exists "tls_iana" "tls_clienthello_iana_org.bin"
  emit_blob_if_exists "quic_google" "quic_initial_www_google_com.bin"
  emit_blob_if_exists "quic_vk" "quic_initial_vk_com.bin"
  emit_blob_if_exists "discord_ip_discovery" "discord-ip-discovery-with-port.bin"
  emit_blob_if_exists "stun_fake" "stun.bin"
  emit_blob_if_exists "zero_256" "zero_256.bin"

  # Подготовка файлов списков
  local excl_domains="$LISTDIR/exclude.list"
  local excl_ipset="$LISTDIR/ipset_exclude.list"
  local user_list="$LISTDIR/user.list"
  local auto_list="$STATEDIR/auto.list"
  local ipset_list="$LISTDIR/ipset.list"
  [ -f "$auto_list" ] || : > "$auto_list"

  local excl_dom_cnt excl_ip_cnt user_cnt ipset_cnt
  excl_dom_cnt=$(list_count "$excl_domains")
  excl_ip_cnt=$(list_count "$excl_ipset")
  user_cnt=$(list_count "$user_list")
  ipset_cnt=$(list_count "$ipset_list")

  # Шаблон excl: исключения доменов и подсетей (подключается в КАЖДЫЙ профиль!)
  HAS_EXCL_TPL=0
  if [ "$excl_dom_cnt" -gt 0 ] || [ "$excl_ip_cnt" -gt 0 ]; then
    HAS_EXCL_TPL=1
    emit_arg "--template=excl"
    [ "$excl_dom_cnt" -gt 0 ] && emit_arg "--hostlist-exclude=$excl_domains"
    [ "$excl_ip_cnt" -gt 0 ] && emit_arg "--ipset-exclude=$excl_ipset"
    emit_arg "--new"
  fi

  # Шаблон hosts: исключения + режим доменов (LIST / AUTO / ALL)
  HAS_HOSTS_TPL=0
  if [ "$HOSTLIST_MODE" = "LIST" ]; then
    HAS_HOSTS_TPL=1
    emit_arg "--template=hosts"
    [ "$HAS_EXCL_TPL" -eq 1 ] && emit_arg "--import=excl"
    [ "$user_cnt" -gt 0 ] && emit_arg "--hostlist=$user_list"
    emit_arg "--new"
  elif [ "$HOSTLIST_MODE" = "AUTO" ]; then
    HAS_HOSTS_TPL=1
    emit_arg "--template=hosts"
    [ "$HAS_EXCL_TPL" -eq 1 ] && emit_arg "--import=excl"
    [ "$user_cnt" -gt 0 ] && emit_arg "--hostlist=$user_list"
    emit_arg "--hostlist-auto=$auto_list"
    emit_arg "--hostlist-auto-fail-threshold=$HOSTLIST_AUTO_FAIL_THRESHOLD"
    emit_arg "--hostlist-auto-fail-time=$HOSTLIST_AUTO_FAIL_TIME"
    emit_arg "--new"
  fi

  # Режим CUSTOM: пользовательская строка аргументов (если не заданы шаблоны вручную,
  # можно ссылаться на excl/hosts через --import=excl / --import=hosts)
  if [ "$STRATEGY_MODE" = "CUSTOM" ]; then
    if [ -z "$NFQWS_ARGS_CUSTOM" ]; then
      log_msg "ОШИБКА: выбран STRATEGY_MODE=CUSTOM, но NFQWS_ARGS_CUSTOM пуст"
      return 1
    fi
    if [ "$HAS_HOSTS_TPL" -eq 1 ]; then
      case "$NFQWS_ARGS_CUSTOM" in
        *--import=*|*--hostlist=*|*--hostlist-exclude=*) ;;
        *) emit_arg "--import=hosts" ;;
      esac
    elif [ "$HAS_EXCL_TPL" -eq 1 ]; then
      case "$NFQWS_ARGS_CUSTOM" in
        *--import=*|*--hostlist-exclude=*|*--ipset-exclude=*) ;;
        *) emit_arg "--import=excl" ;;
      esac
    fi
    emit_custom_tokens "$(subst_strat_line "$NFQWS_ARGS_CUSTOM")"
    return 0
  fi

  # Опциональный профиль по IP (ipset.list) с обязательным --import=excl
  if [ "$ipset_cnt" -gt 0 ]; then
    [ "$HAS_EXCL_TPL" -eq 1 ] && emit_arg "--import=excl"
    emit_arg "--name=ipset_profile"
    emit_arg "--ipset=$ipset_list"
    emit_arg "--filter-tcp=$TCP_PORTS"
    emit_arg "--filter-l7=tls,http"
    emit_arg "--out-range=-d10"
    emit_arg "--payload=tls_client_hello"
    emit_arg "--lua-desync=fake:blob=tls_google:repeats=4:tcp_seq=-10000:tcp_ack=-66000:ip_id=zero:tcp_ts_up:tls_mod=rnd,dupsid"
    emit_arg "--lua-desync=multidisorder:pos=1,midsld"
    emit_arg "--new"
  fi

  # Режим PRESET
  if [ "$STRATEGY_MODE" = "PRESET" ]; then
    emit_preset_strategy "$STRATDIR/$SELECTED_STRATEGY"
    return $?
  fi

  # Режим SMART: раздельные профили с независимыми circular (key=) и --import во ВСЕХ профилях
  # 0) Опциональный профиль Telegram Web/DC/WS (при TELEGRAM_WS=1)
  local tg_list="$LISTDIR/telegram_ws.list"
  if [ "$TELEGRAM_WS" = "1" ] && [ -f "$tg_list" ] && [ "$(list_count "$tg_list")" -gt 0 ]; then
    [ "$HAS_EXCL_TPL" -eq 1 ] && emit_arg "--import=excl"
    emit_arg "--name=smart_telegram_ws"
    emit_arg "--hostlist=$tg_list"
    emit_arg "--filter-tcp=80,443,5222"
    emit_arg "--out-range=-d10"
    emit_arg "--payload=tls_client_hello"
    emit_arg "--lua-desync=fake:blob=tls_google:repeats=4:tcp_seq=-10000:tcp_ack=-66000:ip_id=zero:tcp_ts_up:tls_mod=rnd,dupsid"
    emit_arg "--lua-desync=multidisorder:pos=1,midsld"
    emit_arg "--new"
  fi

  # 1) Опциональный rxdesync (bol-van/zapret2 PR #399) для YouTube TCP/443
  if [ "$RXDESYNC" = "1" ] && [ -f "$LUADIR/rxdesync.lua" ]; then
    [ "$HAS_EXCL_TPL" -eq 1 ] && emit_arg "--import=excl"
    emit_arg "--name=smart_rxdesync"
    emit_arg "--hostlist-domains=youtube.com,youtu.be,googlevideo.com,ytimg.com,ggpht.com"
    emit_arg "--filter-tcp=443"
    emit_arg "--in-range=a"
    emit_arg "--out-range=a"
    emit_arg "--lua-desync=rxdesync:mode=${RXDESYNC_MODE}:guard_win=2:guard_pkts=3:cutoff=handshake:quiet=1"
    emit_arg "--lua-desync=fake:blob=tls_google:repeats=6:tcp_seq=-10000:tcp_ack=-66000:ip_id=zero:tcp_ts_up:tls_mod=rnd,dupsid"
    emit_arg "--lua-desync=multidisorder:pos=1,midsld"
    emit_arg "--new"
  elif [ "$YOUTUBE_WSSIZE" = "1" ]; then
    # 1b) Опциональный wssize_fixer для YouTube (при YOUTUBE_WSSIZE=1 и RXDESYNC=0)
    [ "$HAS_EXCL_TPL" -eq 1 ] && emit_arg "--import=excl"
    emit_arg "--name=smart_yt_wssize"
    emit_arg "--hostlist-domains=youtube.com,youtu.be,googlevideo.com,ytimg.com,ggpht.com"
    emit_arg "--filter-tcp=443"
    emit_arg "--out-range=-d10"
    emit_arg "--lua-desync=wssize_fixer:wsize=1:scale=6"
    emit_arg "--lua-desync=fake:blob=tls_google:repeats=6:tcp_seq=-10000:tcp_ack=-66000:ip_id=zero:tcp_ts_up:tls_mod=rnd,dupsid"
    emit_arg "--lua-desync=multidisorder:pos=1,midsld"
    emit_arg "--new"
  fi

  # 1c) Выделенный профиль для YouTube GGC (*.googlevideo.com):
  # На российских узлах GGC фейки часто блокируются ТСПУ, поэтому чистый multidisorder идет первым.
  if [ "$RXDESYNC" != "1" ] && [ "$YOUTUBE_WSSIZE" != "1" ]; then
    [ "$HAS_EXCL_TPL" -eq 1 ] && emit_arg "--import=excl"
    emit_arg "--name=smart_yt_ggc"
    emit_arg "--hostlist-domains=googlevideo.com"
    emit_arg "--filter-tcp=443"
    emit_arg "--filter-l7=tls"
    emit_arg "--in-range=-s10000"
    emit_arg "--out-range=-d10"
    emit_arg "--payload=all"
    emit_arg "--lua-desync=circular_persist:fails=3:time=120:nld=2:key=smart_yt_ggc"
    emit_arg "--in-range=x0"
    emit_arg "--payload=tls_client_hello"
    emit_arg "--lua-desync=multidisorder:pos=1,sniext+1,midsld,endhost-1:strategy=1"
    emit_arg "--lua-desync=fake:blob=tls_google:repeats=6:tcp_seq=-10000:tcp_ack=-66000:ip_id=zero:tcp_ts_up:tls_mod=rnd,dupsid:strategy=2"
    emit_arg "--lua-desync=multidisorder:pos=1,midsld:strategy=2"
    emit_arg "--lua-desync=fake:blob=fake_default_tls:repeats=4:tcp_ack=-66000:tcp_ts_up:tls_mod=rnd,dupsid:strategy=3"
    emit_arg "--lua-desync=multisplit:pos=1,sniext+1,midsld:seqovl=5:seqovl_pattern=0x1603030000:strategy=3"
    emit_arg "--lua-desync=multisplit:pos=1,sniext+1,midsld:strategy=4"
    emit_arg "--new"
  fi

  # 2) SMART TLS (circular_persist видит входящие RST/inseq>4K для детекции сбоев и сброса cooln)
  if [ "$HAS_HOSTS_TPL" -eq 1 ]; then
    emit_arg "--import=hosts"
  elif [ "$HAS_EXCL_TPL" -eq 1 ]; then
    emit_arg "--import=excl"
  fi
  emit_arg "--name=smart_tls"
  emit_arg "--filter-tcp=$TCP_PORTS"
  emit_arg "--filter-l7=tls"
  emit_arg "--in-range=-s10000"
  emit_arg "--out-range=-d10"
  emit_arg "--payload=all"
  emit_arg "--lua-desync=circular_persist:fails=3:time=120:nld=2:key=smart_tls"
  emit_arg "--in-range=x0"
  emit_arg "--payload=tls_client_hello"
  emit_arg "--lua-desync=fake:blob=tls_google:repeats=6:tcp_seq=-10000:tcp_ack=-66000:ip_id=zero:tcp_ts_up:tls_mod=rnd,dupsid:strategy=1"
  emit_arg "--lua-desync=multidisorder:pos=1,midsld:strategy=1"
  emit_arg "--lua-desync=fake:blob=fake_default_tls:repeats=4:tcp_ack=-66000:tcp_ts_up:tls_mod=rnd,dupsid:strategy=2"
  emit_arg "--lua-desync=multisplit:pos=1,sniext+1,midsld:seqovl=5:seqovl_pattern=0x1603030000:strategy=2"
  emit_arg "--lua-desync=fake:blob=tls_sber:repeats=4:tcp_ack=-66000:badseq:tcp_ts_up:strategy=3"
  emit_arg "--lua-desync=multisplit:pos=1,5,midsld:seqovl=2:seqovl_pattern=0x1603:strategy=3"
  emit_arg "--lua-desync=multidisorder:pos=1,sniext+1,midsld,endhost-1:strategy=4"

  # 3) SMART HTTP (отдельный профиль без второго circular в smart_tls)
  emit_arg "--new"
  if [ "$HAS_HOSTS_TPL" -eq 1 ]; then
    emit_arg "--import=hosts"
  elif [ "$HAS_EXCL_TPL" -eq 1 ]; then
    emit_arg "--import=excl"
  fi
  emit_arg "--name=smart_http"
  emit_arg "--filter-tcp=80,1984,2053,2083,2087,2096,8443"
  emit_arg "--filter-l7=http"
  emit_arg "--out-range=-d10"
  emit_arg "--payload=http_req"
  emit_arg "--lua-desync=fake:blob=fake_default_http:repeats=2:tcp_ack=-66000"
  emit_arg "--lua-desync=http_methodeol:badsum"

  # 4) SMART QUIC (с udp_out=10:udp_in=1 и --in-range=-n5 для реального подсчёта ответов)
  emit_arg "--new"
  if [ "$HAS_HOSTS_TPL" -eq 1 ]; then
    emit_arg "--import=hosts"
  elif [ "$HAS_EXCL_TPL" -eq 1 ]; then
    emit_arg "--import=excl"
  fi
  emit_arg "--name=smart_quic"
  emit_arg "--filter-udp=443"
  emit_arg "--filter-l7=quic"
  emit_arg "--in-range=-n5"
  emit_arg "--out-range=-n12"
  emit_arg "--payload=all"
  emit_arg "--lua-desync=circular_persist:fails=2:time=300:udp_out=10:udp_in=1:nld=2:key=smart_quic"
  emit_arg "--in-range=x0"
  emit_arg "--out-range=<n2"
  emit_arg "--payload=quic_initial"
  emit_arg "--lua-desync=fake:blob=quic_google:repeats=11:strategy=1"
  emit_arg "--lua-desync=fake:blob=quic_vk:repeats=6:strategy=2"
  emit_arg "--lua-desync=udplen:increment=32:min=1100:max=1350:strategy=3"
  if [ "$QUIC_UPGRADE" = "1" ] && [ -f "$LUADIR/quic-upgrade.lua" ]; then
    emit_arg "--lua-desync=quic_upgrade:strategy=4"
  fi

  # 5) Discord Voice / IP discovery / STUN
  emit_arg "--new"
  [ "$HAS_EXCL_TPL" -eq 1 ] && emit_arg "--import=excl"
  emit_arg "--name=smart_voice"
  emit_arg "--filter-udp=19294-19344,50000-50100"
  emit_arg "--filter-l7=discord,stun"
  emit_arg "--out-range=-d10"
  emit_arg "--payload=discord_ip_discovery,stun"
  emit_arg "--lua-desync=fake:blob=discord_ip_discovery:repeats=4"
  emit_arg "--lua-desync=udplen:increment=32:min=100:max=1350"

  # 6) Прочий UDP (WireGuard / STUN / MTProto; unknown на 49152-65535 только при UDP_GAME_FILTER=1)
  emit_arg "--new"
  [ "$HAS_EXCL_TPL" -eq 1 ] && emit_arg "--import=excl"
  emit_arg "--name=smart_udp"
  local udp_payloads
  if [ "$UDP_GAME_FILTER" = "1" ]; then
    emit_arg "--filter-udp=590-600,1400,3478-3481,5349,49152-65535"
    emit_arg "--filter-l7=wireguard,stun,discord,mtproto,unknown"
    udp_payloads="wireguard_initiation,wireguard_response,wireguard_cookie,stun,discord_ip_discovery,mtproto_initial,unknown"
  else
    emit_arg "--filter-udp=590-600,1400,3478-3481,5349"
    emit_arg "--filter-l7=wireguard,stun,discord,mtproto"
    udp_payloads="wireguard_initiation,wireguard_response,wireguard_cookie,stun,discord_ip_discovery,mtproto_initial"
  fi
  emit_arg "--in-range=-n5"
  emit_arg "--out-range=-n12"
  emit_arg "--payload=all"
  emit_arg "--lua-desync=circular_persist:fails=2:time=300:udp_out=10:udp_in=1:nld=2:key=smart_udp"
  emit_arg "--in-range=x0"
  emit_arg "--out-range=-d10"
  emit_arg "--payload=$udp_payloads"
  emit_arg "--lua-desync=fake:blob=stun_fake:repeats=4:strategy=1"
  emit_arg "--lua-desync=fake:blob=zero_256:repeats=4:strategy=2"
  return 0
}

# Безопасный запуск бинарника из файла аргументов (1 аргумент на строку)
# через одинарное квотирование без интерпретации пробелов и glob-символов.
run_nfqws_from_file() {
  local bin="$1"
  local args_file="$2"
  local cmd line esc
  esc=$(printf '%s' "$bin" | sed "s/'/'\\\\''/g")
  cmd="'$esc'"
  while IFS= read -r line || [ -n "$line" ]; do
    esc=$(printf '%s' "$line" | sed "s/'/'\\\\''/g")
    cmd="$cmd '$esc'"
  done < "$args_file"
  (
    set -f
    NFQWS2_STATE_DIR="$STATEDIR"
    export NFQWS2_STATE_DIR
    eval "exec $cmd"
  )
}

# ==============================================================================
# Проверка xt_connbytes ОТДЕЛЬНО для IPv4 и IPv6
# ==============================================================================
has_connbytes_tool() {
  local ipt="$1"
  command -v "$ipt" >/dev/null 2>&1 || return 1
  local ch="NFQWS2_CB_TEST_$$"
  "$ipt" -t mangle -N "$ch" 2>/dev/null || return 1 # глушение-обосновано: проверка модуля ядра
  if "$ipt" -t mangle -A "$ch" -p tcp -m connbytes --connbytes 1:15 --connbytes-mode packets --connbytes-dir original -j RETURN 2>/dev/null; then # глушение-обосновано: проверка наличия xt_connbytes
    "$ipt" -t mangle -F "$ch" 2>/dev/null || true # глушение-обосновано: очистка тестовой цепочки
    "$ipt" -t mangle -X "$ch" 2>/dev/null || true # глушение-обосновано: удаление тестовой цепочки
    return 0
  fi
  "$ipt" -t mangle -F "$ch" 2>/dev/null || true # глушение-обосновано: очистка тестовой цепочки
  "$ipt" -t mangle -X "$ch" 2>/dev/null || true # глушение-обосновано: удаление тестовой цепочки
  return 1
}

# ==============================================================================
# Сбор UID приложений для force_tcp_apps.list (включая рабочие профили)
# ==============================================================================
resolve_force_tcp_uids() {
  local list="$LISTDIR/force_tcp_apps.list"
  [ -f "$list" ] || { printf ''; return 0; }
  local pkg uids="" raw_uid
  while IFS= read -r pkg || [ -n "$pkg" ]; do
    pkg=$(trim_ws "$pkg")
    case "$pkg" in ''|'#'*) continue ;; esac
    # 1) Через dumpsys package (находит UID во всех user-профилях)
    if command -v dumpsys >/dev/null 2>&1; then
      for raw_uid in $(dumpsys package "$pkg" 2>/dev/null | awk '/userId=/{s=$0; sub(/.*userId=/,"",s); sub(/[^0-9].*/,"",s); if(s~/^[0-9]+$/) print s} /appId=/{s=$0; sub(/.*appId=/,"",s); sub(/[^0-9].*/,"",s); if(s~/^[0-9]+$/) print s}'); do # глушение-обосновано: dumpsys может отсутствовать или пакет не установлен
        case " $uids " in *" $raw_uid "*) ;; *) uids="${uids:+$uids }$raw_uid" ;; esac
      done
    fi
    # 2) Резервно через /data/system/packages.list
    if [ -f /data/system/packages.list ]; then
      for raw_uid in $(awk -v p="$pkg" '$1==p && $2~/^[0-9]+$/ {print $2}' /data/system/packages.list 2>/dev/null); do # глушение-обосновано: файл может быть недоступен в тестах
        case " $uids " in *" $raw_uid "*) ;; *) uids="${uids:+$uids }$raw_uid" ;; esac
      done
    fi
  done < "$list"
  printf '%s' "$uids"
}

apply_quic_chain_for_tool() {
  local ipt="$1"
  local uids="$2"
  local apps_cnt="$3"
  command -v "$ipt" >/dev/null 2>&1 || return 0

  "$ipt" -t mangle -N "$CH_QUIC" 2>/dev/null || true # глушение-обосновано: цепочка может уже существовать
  "$ipt" -t mangle -F "$CH_QUIC" 2>/dev/null || true # глушение-обосновано: очистка перед пересборкой

  # Не сбрасываем локальный и VPN-трафик
  "$ipt" -t mangle -A "$CH_QUIC" -o lo -j RETURN 2>/dev/null || true # глушение-обосновано: защитное правило
  "$ipt" -t mangle -A "$CH_QUIC" -o tun+ -j RETURN 2>/dev/null || true # глушение-обосновано: байпас VPN
  "$ipt" -t mangle -A "$CH_QUIC" -o wg+ -j RETURN 2>/dev/null || true # глушение-обосновано: байпас WireGuard
  "$ipt" -t mangle -A "$CH_QUIC" -o ppp+ -j RETURN 2>/dev/null || true # глушение-обосновано: байпас PPP

  if [ "$FORCE_TCP" = "1" ]; then
    if [ "$apps_cnt" -gt 0 ]; then
      local u
      for u in $uids; do
        "$ipt" -t mangle -A "$CH_QUIC" -p udp --dport 443 -m owner --uid-owner "$u" -j DROP 2>/dev/null || true # глушение-обосновано: зависит от xt_owner
      done
    else
      # Пустой список = системный DROP UDP/443
      "$ipt" -t mangle -A "$CH_QUIC" -p udp --dport 443 -j DROP 2>/dev/null || true # глушение-обосновано: правило QUIC drop
    fi
  fi
}

refresh_uids() {
  load_config
  local apps_cnt uids
  apps_cnt=$(list_count "$LISTDIR/force_tcp_apps.list")
  uids=$(resolve_force_tcp_uids)
  printf '%s\n' "$uids" > "$UID_CACHE_FILE" 2>/dev/null || true # глушение-обосновано: кэш для WebUI

  apply_quic_chain_for_tool iptables "$uids" "$apps_cnt"
  if [ "$IPV6_ENABLED" = "1" ]; then
    apply_quic_chain_for_tool ip6tables "$uids" "$apps_cnt"
  fi
  log_msg "Обновлены UID для FORCE_TCP (список=$apps_cnt, найдено=[${uids:-нет}])"
}

# ==============================================================================
# Wi-Fi SSID (автопауза при WIFI_DIRECT_AUTO=1)
# ==============================================================================
get_current_wifi_ssid() {
  local ssid=""
  if command -v cmd >/dev/null 2>&1; then
    ssid=$(cmd wifi status 2>/dev/null | awk -F'"' '/Wifi is connected to/{print $2; exit}') # глушение-обосновано: cmd wifi доступен не везде
  fi
  if [ -z "$ssid" ] && command -v dumpsys >/dev/null 2>&1; then
    ssid=$(dumpsys wifi 2>/dev/null | awk '/mWifiInfo/{match($0,/SSID: "?([^",]+)"?/); if(RSTART>0){s=substr($0,RSTART,RLENGTH); sub(/^SSID: "?/,"",s); sub(/"$/,"",s); if(s!="<unknown ssid>" && s!=""){print s; exit}}}') # глушение-обосновано: резервное чтение SSID
  fi
  printf '%s' "$ssid"
}

is_trusted_wifi_ssid() {
  local cur="$1"
  local f="$LISTDIR/wifi_direct_ssids.list"
  [ -n "$cur" ] || return 1
  [ -f "$f" ] || return 1
  local line
  while IFS= read -r line || [ -n "$line" ]; do
    line=$(trim_ws "$line")
    case "$line" in ''|'#'*) continue ;; esac
    if [ "$line" = "$cur" ]; then
      return 0
    fi
  done < "$f"
  return 1
}

# ==============================================================================
# Управление правилами Netfilter (iptables / ip6tables)
# ==============================================================================
delete_jumps() {
  local ipt="$1"
  command -v "$ipt" >/dev/null 2>&1 || return 0
  while "$ipt" -t mangle -D OUTPUT -j "$CH_QUIC" 2>/dev/null; do :; done # глушение-обосновано: удаление всех дубликатов
  while "$ipt" -t mangle -D OUTPUT -j "$CH_POST" 2>/dev/null; do :; done # глушение-обосновано: удаление всех дубликатов
  while "$ipt" -t mangle -D INPUT -j "$CH_PRE" 2>/dev/null; do :; done # глушение-обосновано: удаление всех дубликатов
  while "$ipt" -t mangle -D FORWARD -j "$CH_FWD" 2>/dev/null; do :; done # глушение-обосновано: удаление всех дубликатов
  while "$ipt" -t mangle -D FORWARD -j "$CH_QUIC" 2>/dev/null; do :; done # глушение-обосновано: удаление старых переходов от v1.1.0
  "$ipt" -t mangle -F "$CH_QUIC" 2>/dev/null || true # глушение-обосновано: цепочка может не существовать
  "$ipt" -t mangle -X "$CH_QUIC" 2>/dev/null || true # глушение-обосновано: цепочка может не существовать
  "$ipt" -t mangle -F "$CH_POST" 2>/dev/null || true # глушение-обосновано: цепочка может не существовать
  "$ipt" -t mangle -X "$CH_POST" 2>/dev/null || true # глушение-обосновано: цепочка может не существовать
  "$ipt" -t mangle -F "$CH_PRE" 2>/dev/null || true # глушение-обосновано: цепочка может не существовать
  "$ipt" -t mangle -X "$CH_PRE" 2>/dev/null || true # глушение-обосновано: цепочка может не существовать
  "$ipt" -t mangle -F "$CH_FWD" 2>/dev/null || true # глушение-обосновано: цепочка может не существовать
  "$ipt" -t mangle -X "$CH_FWD" 2>/dev/null || true # глушение-обосновано: цепочка может не существовать
}

fw_apply_tool() {
  local ipt="$1"
  local use_cb="$2"
  local uids="$3"
  local apps_cnt="$4"
  command -v "$ipt" >/dev/null 2>&1 || return 0

  delete_jumps "$ipt"

  # 1) Цепочка QUIC
  apply_quic_chain_for_tool "$ipt" "$uids" "$apps_cnt"

  local tcp_ipt_ports udp_ipt_ports
  tcp_ipt_ports=$(printf '%s' "$TCP_PORTS" | tr '-' ':')
  udp_ipt_ports=$(printf '%s' "$UDP_PORTS" | tr '-' ':')

  # 2) Цепочка исходящего трафика (OUTPUT)
  "$ipt" -t mangle -N "$CH_POST" 2>/dev/null || return 1 # глушение-обосновано: создание цепочки
  "$ipt" -t mangle -A "$CH_POST" -o lo -j RETURN 2>/dev/null || true # глушение-обосновано: байпас loopback
  "$ipt" -t mangle -A "$CH_POST" -o tun+ -j RETURN 2>/dev/null || true # глушение-обосновано: байпас VPN
  "$ipt" -t mangle -A "$CH_POST" -o wg+ -j RETURN 2>/dev/null || true # глушение-обосновано: байпас WireGuard
  "$ipt" -t mangle -A "$CH_POST" -o ppp+ -j RETURN 2>/dev/null || true # глушение-обосновано: байпас PPP
  "$ipt" -t mangle -A "$CH_POST" -m mark --mark "$MARK_PROCESSED" -j RETURN 2>/dev/null || true # глушение-обосновано: защита от петли
  "$ipt" -t mangle -A "$CH_POST" -m owner --gid-owner "$CH_BYPASS_GID" -j RETURN 2>/dev/null || true # глушение-обосновано: байпас по резервному GID 5999

  # GKI-оптимизация при отсутствии xt_connbytes: пропуск пустых TCP ACK мимо NFQUEUE
  # (не включается при YOUTUBE_WSSIZE=1 или RXDESYNC=1, которым нужны ACK для th_win).
  local ack_max=52
  [ "$ipt" = "ip6tables" ] && ack_max=72
  local use_fastpath=0
  if [ "$use_cb" != "1" ] && [ "$GKI_FASTPATH" = "1" ] && [ "$YOUTUBE_WSSIZE" != "1" ] && [ "$RXDESYNC" != "1" ]; then
    use_fastpath=1
  fi

  if [ "$use_cb" = "1" ]; then
    "$ipt" -t mangle -A "$CH_POST" -p tcp -m multiport --dports "$tcp_ipt_ports" -m connbytes --connbytes 1:15 --connbytes-mode packets --connbytes-dir original -j NFQUEUE --queue-num "$NFQUEUE_NUM" --queue-bypass 2>/dev/null || true # глушение-обосновано: правило NFQUEUE TCP
    "$ipt" -t mangle -A "$CH_POST" -p udp -m multiport --dports "$udp_ipt_ports" -m connbytes --connbytes 1:15 --connbytes-mode packets --connbytes-dir original -j NFQUEUE --queue-num "$NFQUEUE_NUM" --queue-bypass 2>/dev/null || true # глушение-обосновано: правило NFQUEUE UDP
  else
    if [ "$use_fastpath" -eq 1 ]; then
      "$ipt" -t mangle -A "$CH_POST" -p tcp -m multiport --dports "$tcp_ipt_ports" --tcp-flags FIN,SYN,RST,PSH,ACK ACK -m length --length "0:${ack_max}" -j RETURN 2>/dev/null || true # глушение-обосновано: GKI fastpath для пустых TCP ACK
    fi
    "$ipt" -t mangle -A "$CH_POST" -p tcp -m multiport --dports "$tcp_ipt_ports" -j NFQUEUE --queue-num "$NFQUEUE_NUM" --queue-bypass 2>/dev/null || true # глушение-обосновано: резерв без connbytes
    "$ipt" -t mangle -A "$CH_POST" -p udp -m multiport --dports "$udp_ipt_ports" -j NFQUEUE --queue-num "$NFQUEUE_NUM" --queue-bypass 2>/dev/null || true # глушение-обосновано: резерв без connbytes
  fi

  # 3) Цепочка входящих ответов (INPUT) для conntrack/autohostlist
  "$ipt" -t mangle -N "$CH_PRE" 2>/dev/null || true # глушение-обосновано: создание цепочки
  "$ipt" -t mangle -A "$CH_PRE" -i lo -j RETURN 2>/dev/null || true # глушение-обосновано: байпас loopback
  "$ipt" -t mangle -A "$CH_PRE" -i tun+ -j RETURN 2>/dev/null || true # глушение-обосновано: байпас VPN
  "$ipt" -t mangle -A "$CH_PRE" -i wg+ -j RETURN 2>/dev/null || true # глушение-обосновано: байпас WireGuard
  "$ipt" -t mangle -A "$CH_PRE" -i ppp+ -j RETURN 2>/dev/null || true # глушение-обосновано: байпас PPP
  if [ "$use_cb" = "1" ]; then
    "$ipt" -t mangle -A "$CH_PRE" -p tcp -m multiport --sports "$tcp_ipt_ports" -m connbytes --connbytes 1:15 --connbytes-mode packets --connbytes-dir reply -j NFQUEUE --queue-num "$NFQUEUE_NUM" --queue-bypass 2>/dev/null || true # глушение-обосновано: ответы TCP
    "$ipt" -t mangle -A "$CH_PRE" -p udp -m multiport --sports "$udp_ipt_ports" -m connbytes --connbytes 1:10 --connbytes-mode packets --connbytes-dir reply -j NFQUEUE --queue-num "$NFQUEUE_NUM" --queue-bypass 2>/dev/null || true # глушение-обосновано: ответы UDP
  else
    if [ "$use_fastpath" -eq 1 ]; then
      "$ipt" -t mangle -A "$CH_PRE" -p tcp -m multiport --sports "$tcp_ipt_ports" --tcp-flags FIN,SYN,RST,PSH,ACK ACK -m length --length "0:${ack_max}" -j RETURN 2>/dev/null || true # глушение-обосновано: GKI fastpath для пустых TCP ACK
    fi
    "$ipt" -t mangle -A "$CH_PRE" -p tcp -m multiport --sports "$tcp_ipt_ports" -j NFQUEUE --queue-num "$NFQUEUE_NUM" --queue-bypass 2>/dev/null || true # глушение-обосновано: резерв без connbytes
    "$ipt" -t mangle -A "$CH_PRE" -p udp -m multiport --sports "$udp_ipt_ports" -j NFQUEUE --queue-num "$NFQUEUE_NUM" --queue-bypass 2>/dev/null || true # глушение-обосновано: резерв без connbytes
  fi

  # 4) Цепочка раздачи (FORWARD) — с байпасом lo/tun+/wg+/ppp+ и БЕЗ утечки глобального QUIC DROP
  if [ "$ENABLE_HOTSPOT" = "1" ]; then
    "$ipt" -t mangle -N "$CH_FWD" 2>/dev/null || true # глушение-обосновано: создание цепочки раздачи
    "$ipt" -t mangle -A "$CH_FWD" -i lo -j RETURN 2>/dev/null || true # глушение-обосновано: байпас loopback
    "$ipt" -t mangle -A "$CH_FWD" -o lo -j RETURN 2>/dev/null || true # глушение-обосновано: байпас loopback
    "$ipt" -t mangle -A "$CH_FWD" -o tun+ -j RETURN 2>/dev/null || true # глушение-обосновано: байпас VPN
    "$ipt" -t mangle -A "$CH_FWD" -i tun+ -j RETURN 2>/dev/null || true # глушение-обосновано: байпас VPN
    "$ipt" -t mangle -A "$CH_FWD" -o wg+ -j RETURN 2>/dev/null || true # глушение-обосновано: байпас WireGuard
    "$ipt" -t mangle -A "$CH_FWD" -i wg+ -j RETURN 2>/dev/null || true # глушение-обосновано: байпас WireGuard
    "$ipt" -t mangle -A "$CH_FWD" -o ppp+ -j RETURN 2>/dev/null || true # глушение-обосновано: байпас PPP
    "$ipt" -t mangle -A "$CH_FWD" -i ppp+ -j RETURN 2>/dev/null || true # глушение-обосновано: байпас PPP
    "$ipt" -t mangle -A "$CH_FWD" -m mark --mark "$MARK_PROCESSED" -j RETURN 2>/dev/null || true # глушение-обосновано: защита от петли

    if [ "$FORCE_TCP" = "1" ] && [ "$apps_cnt" -eq 0 ] && [ "$FORCE_TCP_HOTSPOT" = "1" ]; then
      "$ipt" -t mangle -A "$CH_FWD" -p udp --dport 443 -j DROP 2>/dev/null || true # глушение-обосновано: только по явному FORCE_TCP_HOTSPOT=1
    fi

    if [ "$use_cb" = "1" ]; then
      "$ipt" -t mangle -A "$CH_FWD" -p tcp -m multiport --dports "$tcp_ipt_ports" -m connbytes --connbytes 1:15 --connbytes-mode packets --connbytes-dir original -j NFQUEUE --queue-num "$NFQUEUE_NUM" --queue-bypass 2>/dev/null || true # глушение-обосновано: транзит TCP
      "$ipt" -t mangle -A "$CH_FWD" -p udp -m multiport --dports "$udp_ipt_ports" -m connbytes --connbytes 1:15 --connbytes-mode packets --connbytes-dir original -j NFQUEUE --queue-num "$NFQUEUE_NUM" --queue-bypass 2>/dev/null || true # глушение-обосновано: транзит UDP
    else
      if [ "$use_fastpath" -eq 1 ]; then
        "$ipt" -t mangle -A "$CH_FWD" -p tcp -m multiport --dports "$tcp_ipt_ports" --tcp-flags FIN,SYN,RST,PSH,ACK ACK -m length --length "0:${ack_max}" -j RETURN 2>/dev/null || true # глушение-обосновано: GKI fastpath для пустых TCP ACK
      fi
      "$ipt" -t mangle -A "$CH_FWD" -p tcp -m multiport --dports "$tcp_ipt_ports" -j NFQUEUE --queue-num "$NFQUEUE_NUM" --queue-bypass 2>/dev/null || true # глушение-обосновано: резерв
      "$ipt" -t mangle -A "$CH_FWD" -p udp -m multiport --dports "$udp_ipt_ports" -j NFQUEUE --queue-num "$NFQUEUE_NUM" --queue-bypass 2>/dev/null || true # глушение-обосновано: резерв
    fi
    "$ipt" -t mangle -I FORWARD 1 -j "$CH_FWD" 2>/dev/null || true # глушение-обосновано: подключение раздачи
  fi

  # Подключение OUTPUT/INPUT (QUIC раньше POST, чтобы не слать в NFQUEUE то, что сбрасывается)
  "$ipt" -t mangle -I OUTPUT 1 -j "$CH_POST" 2>/dev/null || true # глушение-обосновано: подключение OUTPUT
  "$ipt" -t mangle -I OUTPUT 1 -j "$CH_QUIC" 2>/dev/null || true # глушение-обосновано: подключение QUIC drop
  "$ipt" -t mangle -I INPUT 1 -j "$CH_PRE" 2>/dev/null || true # глушение-обосновано: подключение INPUT
}

fw_apply() {
  local apps_cnt uids cb4=0 cb6=0
  apps_cnt=$(list_count "$LISTDIR/force_tcp_apps.list")
  uids=$(resolve_force_tcp_uids)
  printf '%s\n' "$uids" > "$UID_CACHE_FILE" 2>/dev/null || true # глушение-обосновано: кэш для WebUI

  local fp_active=0
  if has_connbytes_tool iptables; then
    cb4=1
  elif [ "$GKI_FASTPATH" = "1" ] && [ "$YOUTUBE_WSSIZE" != "1" ] && [ "$RXDESYNC" != "1" ]; then
    fp_active=1
    log_msg "ВНИМАНИЕ: xt_connbytes отсутствует в iptables (IPv4) — включён GKI_FASTPATH (пропуск пустых TCP ACK <=52B)"
  else
    log_msg "ВНИМАНИЕ: xt_connbytes отсутствует в iptables (IPv4) — в NFQUEUE попадут все пакеты указанных портов"
  fi
  printf '%s\n' "$cb4" > "$RUNDIR/connbytes_v4" 2>/dev/null || true # глушение-обосновано: статус для WebUI
  printf '%s\n' "$fp_active" > "$RUNDIR/gki_fastpath" 2>/dev/null || true # глушение-обосновано: статус для WebUI

  fw_apply_tool iptables "$cb4" "$uids" "$apps_cnt"

  if [ "$IPV6_ENABLED" = "1" ]; then
    if has_connbytes_tool ip6tables; then
      cb6=1
    else
      log_msg "ВНИМАНИЕ: xt_connbytes отсутствует в ip6tables (IPv6)"
    fi
    printf '%s\n' "$cb6" > "$RUNDIR/connbytes_v6" 2>/dev/null || true # глушение-обосновано: статус для WebUI
    fw_apply_tool ip6tables "$cb6" "$uids" "$apps_cnt"
  else
    delete_jumps ip6tables
    printf '0\n' > "$RUNDIR/connbytes_v6" 2>/dev/null || true # глушение-обосновано: статус для WebUI
  fi
}

fw_remove() {
  delete_jumps iptables
  delete_jumps ip6tables
}

# ==============================================================================
# Энергосберегающие хелперы для самовосстановления watch_loop
# ==============================================================================
file_mtime() {
  [ -f "$1" ] || { printf '0'; return 0; }
  stat -c %Y "$1" 2>/dev/null || printf '0' # глушение-обосновано: резерв при отсутствии stat
}

is_screen_awake() {
  if ! command -v dumpsys >/dev/null 2>&1; then
    return 0
  fi
  local pstate
  pstate=$(dumpsys power 2>/dev/null | grep -m1 -E 'mWakefulness=|Display Power:' || printf '') # глушение-обосновано: dumpsys может отсутствовать в минимальном shell
  case "$pstate" in
    *Asleep*|*Dozing*|*OFF*) return 1 ;;
    *) return 0 ;;
  esac
}

is_direct_mode_active() {
  [ "$STRATEGY_MODE" = "PRESET" ] || return 1
  local sf="$STRATDIR/$SELECTED_STRATEGY"
  [ -f "$sf" ] || return 1
  awk '/^#[ \t]*MODE=DIRECT[ \t\r]*$/{found=1; exit} END{exit !found}' "$sf" 2>/dev/null # глушение-обосновано: проверка DIRECT
}

has_general_internet() {
  command -v curl >/dev/null 2>&1 || return 1
  local code
  for u in "https://connectivitycheck.gstatic.com/generate_204" "https://ya.ru/" "https://captive.apple.com/hotspot-detect.html"; do
    code=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 3 --max-time 4 "$u" 2>/dev/null) # глушение-обосновано: проверка наличия интернета
    case "$code" in
      200|204|301|302) return 0 ;;
    esac
  done
  return 1
}

quick_probe_ok() {
  command -v curl >/dev/null 2>&1 || return 0
  local pf="$LISTDIR/probe_hosts.list"
  local tested=0 line trimmed host exp_code path rest url code
  if [ -f "$pf" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      trimmed=$(trim_ws "$line")
      case "$trimmed" in ''|'#'*) continue ;; esac
      host="$trimmed"; exp_code=""; path="/"
      case "$trimmed" in
        *=*//*)
          host="${trimmed%%=*}"
          rest="${trimmed#*=}"
          exp_code="${rest%%//*}"
          path="/${rest#*//}"
          ;;
        *=*)
          host="${trimmed%%=*}"
          exp_code="${trimmed#*=}"
          ;;
      esac
      [ -z "$host" ] && continue
      url="https://${host}${path}"
      code=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 4 --max-time 6 -A 'Mozilla/5.0' "$url" 2>/dev/null) # глушение-обосновано: быстрая проверка
      code=$(num_or "$code" 0)
      tested=$((tested + 1))
      if [ -n "$exp_code" ]; then
        [ "$code" -eq "$exp_code" ] && return 0
      else
        case "$code" in 2[0-9][0-9]|3[0-9][0-9]) return 0 ;; esac
      fi
      [ "$tested" -ge 2 ] && break
    done < "$pf"
  fi
  [ "$tested" -eq 0 ] && return 0
  return 1
}

# ==============================================================================
# Фоновый наблюдатель: авторестарт + энергосберегающий Auto-Failover + UID + Wi-Fi + ротация
# ==============================================================================
watch_loop() {
  exec </dev/null >/dev/null 2>&1
  printf '%s\n' "$$" > "$WATCH_PIDFILE" 2>/dev/null || true # глушение-обосновано: сохранение PID наблюдателя
  local last_uids="" cur_uids="" apps_cnt cur_ssid trusted=0 was_paused=0
  local last_pkg_mtime="" cur_pkg_mtime="" last_apps_mtime="" cur_apps_mtime=""
  local last_probe_ts=0 cooldown_until=0 fail_streak=0 now=0 restarted_once=0
  local ctrl_bin="$MODDIR/bin/nfqws2-control"

  last_uids=$(cat "$UID_CACHE_FILE" 2>/dev/null || printf '') # глушение-обосновано: начальное значение из кэша
  last_pkg_mtime=$(file_mtime /data/system/packages.list)
  last_apps_mtime=$(file_mtime "$LISTDIR/force_tcp_apps.list")
  last_probe_ts=$(date +%s 2>/dev/null || printf '0') # глушение-обосновано: старт отсчета

  while :; do
    sleep "$FORCE_TCP_WATCH_INTERVAL" || break
    load_config

    # 1) Ротация журналов во время работы
    [ "$LOG_LEVEL" = "1" ] && rotate_log_if_needed "$DEBUG_LOG"
    rotate_log_if_needed "$LOGFILE"

    # 2) Проверка, не остановлена ли служба пользователем
    [ -f "$DESIRED_STOPPED_FILE" ] && continue

    # 3) Автопауза на доверенном Wi-Fi (при WIFI_DIRECT_AUTO=1)
    if [ "$WIFI_DIRECT_AUTO" = "1" ]; then
      cur_ssid=$(get_current_wifi_ssid)
      trusted=0
      if [ -n "$cur_ssid" ] && is_trusted_wifi_ssid "$cur_ssid"; then
        trusted=1
      fi
      if [ -f "$WIFI_PAUSED_FILE" ]; then was_paused=1; else was_paused=0; fi
      if [ "$trusted" -eq 1 ] && [ "$was_paused" -eq 0 ]; then
        log_msg "Wi-Fi '$cur_ssid' в wifi_direct_ssids.list — включаю автопаузу (DIRECT)"
        : > "$WIFI_PAUSED_FILE"
        fw_remove
        kill_own_pids
        continue
      elif [ "$trusted" -eq 0 ] && [ "$was_paused" -eq 1 ]; then
        log_msg "Покинул доверенный Wi-Fi — возобновляю обход"
        rm -f "$WIFI_PAUSED_FILE" 2>/dev/null || true # глушение-обосновано: снятие флага паузы
        start_core
        last_uids=$(cat "$UID_CACHE_FILE" 2>/dev/null || printf '') # глушение-обосновано: синхронизация кэша
        fail_streak=0
        restarted_once=0
        continue
      fi
      [ "$trusted" -eq 1 ] && continue
    else
      if [ -f "$WIFI_PAUSED_FILE" ]; then
        rm -f "$WIFI_PAUSED_FILE" 2>/dev/null || true # глушение-обосновано: автопауза выключена пользователем
      fi
    fi

    # 4) Авторестарт при неожиданном падении процесса (кроме DIRECT)
    if ! is_running && ! is_direct_mode_active; then
      log_msg "Обнаружено падение nfqws2 — выполняю автозапуск"
      if ! start_core; then
        log_msg "Автозапуск nfqws2 завершился с ошибкой"
      fi
      last_uids=$(cat "$UID_CACHE_FILE" 2>/dev/null || printf '') # глушение-обосновано: синхронизация кэша
      continue
    fi

    # 5) Проверка UID только если изменился packages.list или force_tcp_apps.list (экономия CPU/АКБ)
    if [ "$FORCE_TCP" = "1" ] && is_running; then
      cur_pkg_mtime=$(file_mtime /data/system/packages.list)
      cur_apps_mtime=$(file_mtime "$LISTDIR/force_tcp_apps.list")
      if [ "$cur_pkg_mtime" != "$last_pkg_mtime" ] || [ "$cur_apps_mtime" != "$last_apps_mtime" ]; then
        last_pkg_mtime="$cur_pkg_mtime"
        last_apps_mtime="$cur_apps_mtime"
        apps_cnt=$(list_count "$LISTDIR/force_tcp_apps.list")
        if [ "$apps_cnt" -gt 0 ]; then
          cur_uids=$(resolve_force_tcp_uids)
          if [ "$cur_uids" != "$last_uids" ]; then
            log_msg "Обнаружено изменение UID ($last_uids -> $cur_uids), пересобираю NFQWS2_QUIC"
            last_uids="$cur_uids"
            printf '%s\n' "$cur_uids" > "$UID_CACHE_FILE" 2>/dev/null || true # глушение-обосновано: обновление кэша
            apply_quic_chain_for_tool iptables "$cur_uids" "$apps_cnt"
            [ "$IPV6_ENABLED" = "1" ] && apply_quic_chain_for_tool ip6tables "$cur_uids" "$apps_cnt"
          fi
        fi
      fi
    fi

    # 6) Энергосберегающий Auto-Failover (только при включённом экране)
    if [ "$AUTO_FAILOVER" = "1" ] && is_running && ! is_direct_mode_active; then
      now=$(date +%s 2>/dev/null || printf '0') # глушение-обосновано: текущее время
      now=$(num_or "$now" 0)
      if [ "$now" -ge "$cooldown_until" ] && [ $((now - last_probe_ts)) -ge "$AUTO_FAILOVER_INTERVAL" ]; then
        if ! is_screen_awake; then
          continue
        fi
        last_probe_ts="$now"
        if quick_probe_ok; then
          fail_streak=0
          restarted_once=0
        else
          fail_streak=$((fail_streak + 1))
          log_msg "Auto-Failover: сбой проверки доступности ($fail_streak/2)"
          if [ "$fail_streak" -ge 2 ]; then
            if ! has_general_internet; then
              log_msg "Auto-Failover: нет общего интернета — переключение стратегии пропущено"
              fail_streak=0
              continue
            fi
            if [ "$restarted_once" -eq 0 ]; then
              restarted_once=1
              fail_streak=1
              log_msg "Auto-Failover: перезапускаю nfqws2 перед перебором стратегий"
              if ! start_core; then
                log_msg "Auto-Failover: перезапуск nfqws2 завершился с ошибкой"
              fi
            else
              log_msg "Auto-Failover: запускаю автоподбор стратегии..."
              if [ -f "$ctrl_bin" ] && sh "$ctrl_bin" auto-select --apply >> "$LOGFILE" 2>&1; then # глушение-обосновано: вывод логируется в service.log
                log_msg "Auto-Failover: автоподбор завершён"
                fail_streak=0
                restarted_once=0
              else
                log_msg "Auto-Failover: рабочая стратегия не найдена — пауза ${AUTO_FAILOVER_COOLDOWN}с"
                cooldown_until=$((now + AUTO_FAILOVER_COOLDOWN))
                fail_streak=0
                restarted_once=0
              fi
            fi
          fi
        fi
      fi
    fi
  done
}

# ==============================================================================
# Команды жизненного цикла
# ==============================================================================
start_core() {
  local bin
  bin=$(detect_abi_bin)
  if [ ! -x "$bin" ]; then
    log_msg "ОШИБКА: бинарник nfqws2 не найден или не исполняем: $bin"
    return 1
  fi

  local args_file="$RUNDIR/nfqws2.args"
  assemble_nfqws_args_file "$args_file" 1
  local rc=$?
  if [ "$rc" -eq 2 ]; then
    fw_remove
    kill_own_pids
    system_config_restore
    cp -f "$args_file" "$LAST_ARGS_FILE" 2>/dev/null || true # глушение-обосновано: сохраняем для диагностики
    log_msg "Режим DIRECT ($SELECTED_STRATEGY) — обход отключен"
    return 0
  elif [ "$rc" -ne 0 ]; then
    log_msg "ОШИБКА: сборка аргументов nfqws2 завершилась с кодом $rc"
    return 1
  fi

  cp -f "$args_file" "$LAST_ARGS_FILE" 2>/dev/null || true # глушение-обосновано: сохраняем итоговые аргументы для dry-run/WebUI
  kill_own_pids
  system_config_apply

  log_msg "Запуск nfqws2 (mode=$STRATEGY_MODE, preset=$SELECTED_STRATEGY, hostlist=$HOSTLIST_MODE, qnum=$NFQUEUE_NUM)"
  local startup_log="$LOGDIR/nfqws2-startup.log"
  : > "$startup_log" 2>/dev/null || true # глушение-обосновано: журнал последней попытки запуска
  run_nfqws_from_file "$bin" "$args_file" </dev/null >"$startup_log" 2>&1
  local spawn_rc=$?
  if [ "$spawn_rc" -ne 0 ]; then
    local err_line
    err_line=$(grep -v '^$' "$startup_log" 2>/dev/null | tail -n 1 | tr -d '\r') # глушение-обосновано: извлечение причины ошибки
    log_msg "ОШИБКА: nfqws2 не запустился (rc=$spawn_rc)${err_line:+: $err_line}"
    system_config_restore
    return 1
  fi

  # Ожидание создания pidfile и проверки живучести
  local i=0
  while [ "$i" -lt 15 ]; do
    is_running && break
    sleep 0.1 2>/dev/null || sleep 1 # глушение-обосновано: совместимость с простым sleep
    i=$((i + 1))
  done

  if ! is_running; then
    log_msg "ОШИБКА: процесс nfqws2 завершился сразу после запуска (проверьте аргументы и LOG_LEVEL=1)"
    system_config_restore
    return 1
  fi

  fw_apply
  local nfq_pid
  nfq_pid=$(cat "$PIDFILE" 2>/dev/null || printf '') # глушение-обосновано: информационная запись
  if [ -n "$nfq_pid" ] && [ -w "/proc/$nfq_pid/oom_score_adj" ]; then
    printf '%s\n' "-200" > "/proc/$nfq_pid/oom_score_adj" 2>/dev/null || true # глушение-обосновано: защита от LMK
  fi
  log_msg "nfqws2 успешно запущен (PID=$nfq_pid)"
  return 0
}

spawn_watch_loop() {
  stop_watch_loop
  if command -v setsid >/dev/null 2>&1; then
    setsid sh "$MODDIR/service.sh" _watch </dev/null >/dev/null 2>&1 &
  elif command -v nohup >/dev/null 2>&1; then
    nohup sh "$MODDIR/service.sh" _watch </dev/null >/dev/null 2>&1 &
  else
    sh "$MODDIR/service.sh" _watch </dev/null >/dev/null 2>&1 &
  fi
}

cmd_start() {
  local respect_desired="${1:-0}"
  load_config
  if [ "$respect_desired" = "1" ] && [ -f "$DESIRED_STOPPED_FILE" ]; then
    log_msg "Служба ранее остановлена пользователем (desired_stopped), автозапуск пропущен"
    return 0
  fi
  rm -f "$DESIRED_STOPPED_FILE" "$WIFI_PAUSED_FILE" 2>/dev/null || true # глушение-обосновано: явный запуск снимает паузу и стоп

  if [ "$WIFI_DIRECT_AUTO" = "1" ]; then
    local cur_ssid
    cur_ssid=$(get_current_wifi_ssid)
    if [ -n "$cur_ssid" ] && is_trusted_wifi_ssid "$cur_ssid"; then
      : > "$WIFI_PAUSED_FILE"
      log_msg "Текущая Wi-Fi сеть '$cur_ssid' в wifi_direct_ssids.list — служба в автопаузе"
      spawn_watch_loop
      return 0
    fi
  fi

  if start_core; then
    spawn_watch_loop
    return 0
  fi
  return 1
}

cmd_stop() {
  local keep_desired="${1:-}"
  load_config
  if [ "$keep_desired" != "keep-desired" ]; then
    : > "$DESIRED_STOPPED_FILE"
  fi
  rm -f "$WIFI_PAUSED_FILE" 2>/dev/null || true # глушение-обосновано: явный стоп приоритетнее автопаузы
  stop_watch_loop
  fw_remove
  kill_own_pids
  system_config_restore
  log_msg "nfqws2 остановлен"
  return 0
}

cmd_reload() {
  load_config
  if [ -f "$DESIRED_STOPPED_FILE" ]; then
    log_msg "reload пропущен: служба остановлена пользователем"
    return 0
  fi
  if is_running; then
    # При перезагрузке пересобираем и аргументы, и правила фаервола
    cmd_start 0
  else
    cmd_start 0
  fi
}

cmd_restart() {
  stop_watch_loop
  fw_remove
  kill_own_pids
  system_config_restore
  cmd_start 0
}

# Безопасный аварийный сброс (БЕЗ killall и слепого обхода чужих процессов)
cmd_unstick() {
  load_config
  log_msg "Выполняется аварийный сброс (unstick)..."
  stop_watch_loop
  fw_remove
  kill_own_pids
  system_config_restore
  rm -f "$WIFI_PAUSED_FILE" "$DESIRED_STOPPED_FILE" 2>/dev/null || true # глушение-обосновано: полный сброс состояния
  sleep 1
  cmd_start 0
}

cmd_dry_run() {
  load_config
  local tmp="$RUNDIR/dry_run.$$.args"
  assemble_nfqws_args_file "$tmp" 0
  local rc=$?
  if [ "$rc" -eq 2 ]; then
    printf 'MODE=DIRECT (%s)\n' "$SELECTED_STRATEGY"
    rm -f "$tmp" 2>/dev/null || true # глушение-обосновано: очистка
    return 0
  elif [ "$rc" -ne 0 ]; then
    rm -f "$tmp" 2>/dev/null || true # глушение-обосновано: очистка
    return "$rc"
  fi
  cat "$tmp"
  rm -f "$tmp" 2>/dev/null || true # глушение-обосновано: очистка
  return 0
}

cmd_status() {
  load_config
  if [ -f "$DESIRED_STOPPED_FILE" ]; then
    printf 'STOPPED\n'
  elif [ -f "$WIFI_PAUSED_FILE" ]; then
    printf 'WIFI_PAUSED\n'
  elif is_running; then
    printf 'RUNNING PID=%s\n' "$(cat "$PIDFILE" 2>/dev/null)" # глушение-обосновано: вывод PID
  else
    printf 'INACTIVE\n'
  fi
}

# Ожидание загрузки Android при вызове из Magisk/KernelSU boot-скрипта
boot_wait() {
  [ -n "$NFQWS2_ROOT_DIR" ] && return 0
  local i=0
  while [ "$i" -lt 60 ]; do
    if [ "$(getprop sys.boot_completed 2>/dev/null)" = "1" ]; then # глушение-обосновано: ожидание завершения загрузки ОС
      break
    fi
    sleep 2
    i=$((i + 1))
  done
  sleep 3
}

ACTION="${1:-boot}"
case "$ACTION" in
  boot)
    boot_wait
    cmd_start 1
    ;;
  start)
    cmd_start 0
    ;;
  stop)
    cmd_stop "${2:-}"
    ;;
  firewall_stop)
    fw_remove
    ;;
  restart)
    cmd_restart
    ;;
  reload)
    cmd_reload
    ;;
  restart-core)
    load_config
    fw_remove
    kill_own_pids
    system_config_restore
    start_core
    ;;
  unstick|recover)
    cmd_unstick
    ;;
  refresh-uids)
    refresh_uids
    ;;
  dry-run)
    cmd_dry_run
    ;;
  status)
    cmd_status
    ;;
  _watch)
    load_config
    watch_loop
    ;;
  *)
    printf 'Использование: %s {start|stop|restart|reload|unstick|refresh-uids|dry-run|status}\n' "$0" >&2
    exit 1
    ;;
esac
