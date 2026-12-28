#!/system/bin/sh
# nfqws2-android — сценарий удаления модуля
umask 077

MODDIR="${0%/*}"
case "$MODDIR" in /*) ;; *) MODDIR="$(cd "$MODDIR" 2>/dev/null && pwd)" ;; esac # глушение-обосновано: каталог мог исчезнуть, запуск в этом случае прерывается по коду возврата

SERVICE="$MODDIR/service.sh"
[ -f "$SERVICE" ] || SERVICE="/data/adb/modules/nfqws2-android/service.sh"

# keep-desired: удаление модуля не должно оставлять после себя запрет
# автозапуска, который переживет повторную установку.
if [ -f "$SERVICE" ]; then
  sh "$SERVICE" stop keep-desired
  sh "$SERVICE" firewall_stop
fi

CONFDIR="/data/adb/nfqws2"
rm -rf "$CONFDIR/state" "$CONFDIR/logs" 2>/dev/null # глушение-обосновано: каталогов может не быть, если модуль ни разу не запускался

exit 0
