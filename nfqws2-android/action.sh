#!/system/bin/sh
# nfqws2-android — Action Button Handler
umask 077

MODDIR="${0%/*}"
case "$MODDIR" in /*) ;; *) MODDIR="$(cd "$MODDIR" 2>/dev/null && pwd)" ;; esac # глушение-обосновано: при неудачном cd MODDIR остается относительным, и ниже используется абсолютный путь к контроллеру

CONTROL="$MODDIR/bin/nfqws2-control"
[ -x "$CONTROL" ] || CONTROL="/data/adb/modules/nfqws2-android/bin/nfqws2-control"

echo "=== nfqws2-android (eCubz) ==="
echo ""

if [ -f "$CONTROL" ]; then
  sh "$CONTROL" status
  echo ""
  echo "Перезагрузка конфигурации, списков и правил..."
  sh "$CONTROL" reload
  echo ""
  sh "$CONTROL" status
else
  echo "Ошибка: nfqws2-control не найден"
fi
echo ""
echo "=== Завершено ==="
