#!/system/bin/sh
# Общие функции модуля nfqws2-android.
# Файл подключается через "." из service.sh и bin/nfqws2-control.
# Реализации избегают regex-классов [[:space:]] в grep/sed/awk, чтобы не
# натыкаться на падения toybox 0.8.9 (Android 14).

# Обрезка пробелов, табуляций и возврата каретки без regex-движка.
trim_ws() {
  local v="$1"
  local cr
  cr=$(printf '\r')
  while :; do
    case "$v" in
      ' '*|'	'*|"$cr"*) v="${v#?}" ;;
      *' '|*'	'|*"$cr") v="${v%?}" ;;
      *) break ;;
    esac
  done
  printf '%s' "$v"
}

# Подсчет непустых некомментарных строк файла.
list_count() {
  [ -f "$1" ] || { printf '0'; return 0; }
  local cnt=0 line
  cnt=$(awk '/^[ \t\r]*$/{next} /^[ \t\r]*#/{next} {n++} END{print n+0}' "$1" 2>/dev/null) # глушение-обосновано: при отказе awk ниже выполняется резервный подсчет на чистом shell
  case "$cnt" in ''|*[!0-9]*) cnt="" ;; esac
  if [ -z "$cnt" ]; then
    cnt=0
    while IFS= read -r line || [ -n "$line" ]; do
      line=$(trim_ws "$line")
      case "$line" in ''|'#'*) continue ;; esac
      cnt=$((cnt + 1))
    done < "$1"
  fi
  printf '%s' "$cnt"
}

# Проверка целого неотрицательного числа с удалением ведущих нулей (000 -> 0).
num_or() {
  local v="$1"
  case "$v" in
    ''|*[!0-9]*)
      printf '%s' "$2"
      return 0
      ;;
  esac
  while [ "${v#0}" != "$v" ] && [ "$v" != "0" ]; do
    v="${v#0}"
  done
  printf '%s' "$v"
}

# Экранирование строки для безопасной вставки в JSON без sed-циклов.
json_escape() {
  awk 'BEGIN {
    ORS = ""
    first = 1
  }
  {
    if (!first) printf "\\n"
    first = 0
    s = $0
    sub(/\r$/, "", s)
    gsub(/\\/, "\\\\", s)
    gsub(/"/, "\\\"", s)
    gsub(/\t/, "\\t", s)
    printf "%s", s
  }' <<JSON_ESC_EOF
$1
JSON_ESC_EOF
}

# Экранирование значения для двойных кавычек shell-конфига (nfqws2.conf).
conf_escape_value() {
  printf '%s' "$1" | awk 'BEGIN { ORS="" }
  {
    s = $0
    gsub(/\r/, "", s)
    gsub(/\\/, "\\\\", s)
    gsub(/"/, "\\\"", s)
    gsub(/\$/, "\\$", s)
    gsub(/`/, "\\`", s)
    printf "%s", s
  }'
}

# Атомарная запись файла из stdin: пишем в соседний tmp и переименовываем.
# При ошибке записи исходный файл остается нетронутым.
atomic_write_stdin() {
  local target="$1"
  local dir tmp
  dir="${target%/*}"
  [ "$dir" = "$target" ] && dir="."
  mkdir -p "$dir" 2>/dev/null || return 1 # глушение-обосновано: каталог может уже существовать, фактическая ошибка создания отловится ниже
  tmp="$target.tmp.$$"
  if cat > "$tmp"; then
    chmod 0644 "$tmp" 2>/dev/null || true # глушение-обосновано: отказ chmod на отдельных ФС не мешает атомарному переносу
    mv -f "$tmp" "$target" || { rm -f "$tmp" 2>/dev/null; return 1; } # глушение-обосновано: очистка временного файла при ошибке mv
    return 0
  fi
  rm -f "$tmp" 2>/dev/null # глушение-обосновано: временный файл мог не создаться при отказе записи
  return 1
}

# Атомарная запись значения строки в файл.
atomic_write_text() {
  local target="$1"
  local content="$2"
  printf '%s\n' "$content" | atomic_write_stdin "$target"
}

# Обновление ключа KEY="VALUE" в конфиге без regex-класса [[:space:]].
# Значение безопасно экранируется для подключения конфига через ".".
set_conf_kv() {
  local file="$1"
  local key="$2"
  local raw_val="$3"
  local fallback="${4:-}"
  case "$key" in
    ''|*[!A-Za-z0-9_]*)
      echo "Недопустимое имя параметра конфигурации: $key" >&2
      return 1
      ;;
  esac
  if [ ! -f "$file" ]; then
    if [ -n "$fallback" ] && [ -f "$fallback" ]; then
      cp -f "$fallback" "$file" 2>/dev/null || : > "$file" # глушение-обосновано: при недоступном шаблоне создается новый файл
    else
      : > "$file"
    fi
  fi

  local val
  val=$(conf_escape_value "$raw_val")
  local tmp="$file.tmp.$$"
  local found=0 line trimmed
  : > "$tmp" || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    trimmed=$(trim_ws "$line")
    case "$trimmed" in
      "${key}="*)
        printf '%s="%s"\n' "$key" "$val" >> "$tmp" || { rm -f "$tmp" 2>/dev/null; return 1; } # глушение-обосновано: очистка tmp при ошибке записи
        found=1
        ;;
      *)
        printf '%s\n' "$line" >> "$tmp" || { rm -f "$tmp" 2>/dev/null; return 1; } # глушение-обосновано: очистка tmp при ошибке записи
        ;;
    esac
  done < "$file"
  if [ "$found" -eq 0 ]; then
    printf '%s="%s"\n' "$key" "$val" >> "$tmp" || { rm -f "$tmp" 2>/dev/null; return 1; } # глушение-обосновано: очистка tmp при ошибке записи
  fi
  chmod 0644 "$tmp" 2>/dev/null || true # глушение-обосновано: отказ chmod не меняет содержимое файла
  mv -f "$tmp" "$file" || { rm -f "$tmp" 2>/dev/null; return 1; } # глушение-обосновано: очистка tmp при ошибке переноса
  return 0
}

# Проверка, что PID в pidfile принадлежит живому процессу nfqws2.
is_nfqws_pid() {
  local pidfile="$1"
  [ -f "$pidfile" ] || return 1
  local pid comm
  pid=$(cat "$pidfile" 2>/dev/null) # глушение-обосновано: pidfile мог исчезнуть между проверкой и чтением
  case "$pid" in ''|0|*[!0-9]*) return 1 ;; esac
  kill -0 "$pid" 2>/dev/null || return 1 # глушение-обосновано: процесс мог завершиться сам
  comm=$(cat "/proc/$pid/comm" 2>/dev/null) # глушение-обосновано: процесс мог исчезнуть между kill -0 и чтением comm
  [ "$comm" = "nfqws2" ] || return 1
  return 0
}
