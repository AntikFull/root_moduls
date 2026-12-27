#!/system/bin/sh
# AI Unblock RU — безопасная загрузка runtime-настроек без source/eval.

AIUNBLOCK_CONFIG_FILE="${AIUNBLOCK_CONFIG_FILE:-$MODDIR/install.conf}"

_config_read_raw() {
  local file="$1" key="$2"
  [ -r "$file" ] || return 1
  sed -n "s/^${key}=//p" "$file" 2>/dev/null | tail -n 1 | tr -d '\r'
}

_sanitize_blocked_loc() {
  local raw="$1" out="" part
  case "$raw" in
    off|OFF|Off) echo ""; return 0 ;;
  esac
  for part in $(printf '%s' "$raw" | tr ',' ' '); do
    case "$part" in
      [A-Za-z][A-Za-z])
        part=$(printf '%s' "$part" | tr 'a-z' 'A-Z')
        case ",$out," in *",$part,"*) ;; *) out="${out:+$out,}$part" ;; esac
        ;;
    esac
  done
  echo "$out"
}

config_load() {
  local file="${1:-$AIUNBLOCK_CONFIG_FILE}" value

  ENABLE_APP_LOCALE=0
  FAIL_MODE=0
  BLOCKED_LOC="RU,BY"
  GEMINI_APP_MODE="dnat"
  BLOCK_DOT=0

  value=$(_config_read_raw "$file" ENABLE_APP_LOCALE)
  case "$value" in 0|1) ENABLE_APP_LOCALE="$value" ;; esac

  value=$(_config_read_raw "$file" FAIL_MODE)
  case "$value" in
    0|1) FAIL_MODE="$value" ;;
    direct) FAIL_MODE=0 ;;
    block) FAIL_MODE=1 ;;
  esac

  value=$(_config_read_raw "$file" BLOCKED_LOC)
  if [ -n "$value" ]; then
    case "$value" in
      off|OFF|Off) BLOCKED_LOC="" ;;
      *)
        value=$(_sanitize_blocked_loc "$value")
        [ -n "$value" ] && BLOCKED_LOC="$value"
        ;;
    esac
  fi

  value=$(_config_read_raw "$file" GEMINI_APP_MODE)
  case "$value" in
    dnat|DNAT) GEMINI_APP_MODE="dnat" ;;
    sni|SNI) GEMINI_APP_MODE="sni" ;;
  esac

  value=$(_config_read_raw "$file" BLOCK_DOT)
  case "$value" in 0|1) BLOCK_DOT="$value" ;; esac
}

config_write() {
  local file="${1:-$AIUNBLOCK_CONFIG_FILE}" tmp
  tmp="$file.tmp.$$"
  umask 022
  {
    echo "# AI Unblock RU — пользовательские настройки"
    echo "#"
    echo "# Основной обход ChatGPT/Gemini/Claude/Grok/NotebookLM работает автоматически"
    echo "# только для приложений из apps.list и apps.user.list."
    echo "#"
    echo "# Для переключателей: 0 = выключено, 1 = включено."
    echo ""
    echo "# Принудительно выставлять английский язык (en-US) для поддерживаемых AI-приложений."
    echo "# 0 = не менять язык приложений; 1 = включить en-US. По умолчанию: 0."
    echo "ENABLE_APP_LOCALE=${ENABLE_APP_LOCALE:-0}"
    echo ""
    echo "# Поведение выбранных AI-приложений, если обход временно недоступен."
    echo "# 0 = при аварии обхода разрешить прямое подключение."
    echo "# 1 = при аварии обхода запретить прямой выход до восстановления AI Unblock."
    echo "# Рекомендуемое значение: 0."
    echo "FAIL_MODE=${FAIL_MODE:-0}"
    echo ""
    echo "# Страны, выход через которые считается НЕ обходом блокировки."
    echo "# Проверяется по данным Cloudflare (/cdn-cgi/trace) при выборе gateway."
    echo "# Список двухбуквенных кодов через запятую (например RU,BY) или off. По умолчанию: RU,BY."
    echo "BLOCKED_LOC=${BLOCKED_LOC:-off}"
    echo ""
    echo "# Режим для отдельного приложения Gemini (com.google.android.apps.bard / barx)."
    echo "# dnat = весь TCP:443 через шлюз (безопаснее, исключает утечку страны на новых доменах)."
    echo "# sni = только AI-домены через SNI-роутер (direct_only.conf идёт напрямую)."
    echo "GEMINI_APP_MODE=${GEMINI_APP_MODE:-dnat}"
    echo ""
    echo "# Блокировка зашитого DoT (TCP:853) для целевых AI-приложений."
    echo "# 0 = выключено; 1 = отклонять TCP:853 (не затрагивает сам модуль и VPN)."
    echo "BLOCK_DOT=${BLOCK_DOT:-0}"
  } > "$tmp" || return 1
  chmod 0644 "$tmp" 2>/dev/null
  mv -f "$tmp" "$file"
}
