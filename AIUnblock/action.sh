#!/system/bin/sh
MODDIR=${0%/*}
CTL="$MODDIR/bin/aiunblockctl"
PUBLIC_LOG_DIR="/sdcard/eCubz/AIUnblock/logs"
REPORT_FILE="$PUBLIC_LOG_DIR/AIUnblock_report.txt"

echo "AI Unblock: Синхронизация SmartDNS с GitHub и перепроверка..."
if [ ! -x "$CTL" ]; then
  echo "Ошибка: бинарный файл управления отсутствует."
  exit 1
fi

echo "--- Шаг 1: Каталог SmartDNS_Manager ---"
"$CTL" sync || echo "Предупреждение: не удалось обновить каталог с GitHub; используется текущий список."

echo "--- Шаг 2: Перепроверка шлюзов и правил ---"
"$CTL" reload --wait || true

echo "--- Фактический статус ---"
if [ -r "$REPORT_FILE" ]; then
  cat "$REPORT_FILE"
else
  "$CTL" status
fi

echo "--- Диагностика ---"
"$CTL" diag manual
echo "Логи: $PUBLIC_LOG_DIR"
