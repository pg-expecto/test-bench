#!/usr/bin/env bash
#
# Удаление подкаталогов резервных копий вида YYYYMMDDTHH24MI,
# созданных более RETENTION_DAYS дней назад.
#
# Безопасность:
#   - удаляются ТОЛЬКО каталоги, имя которых строго соответствует шаблону
#     ^[0-9]{8}T[0-9]{4}$ (это наши результирующие папки);
#   - файлы в корне BACKUP_DIR (например, старый backup.log) не трогаются;
#   - симлинки не разыменовываются (find -type d -not -type l).
#
set -euo pipefail

BACKUP_DIR="/backup/pg_backup"
RETENTION_DAYS=7
LOG_FILE="${BACKUP_DIR}/cleanup.log"

# ---------- Проверки ----------
if [[ ! -d "$BACKUP_DIR" ]]; then
    echo "ОШИБКА: каталог ${BACKUP_DIR} не существует." >&2
    exit 1
fi

if pgrep -u "$(id -un)" -x pg_basebackup >/dev/null 2>&1; then
    echo "pg_basebackup выполняется — очистка отложена."
    exit 0
fi

# Логируем и в консоль (её cron перенаправит в свой файл), и в cleanup.log
exec > >(tee -a "$LOG_FILE") 2>&1

echo "============================================================"
echo "Запуск очистки: $(date '+%Y-%m-%d %H:%M:%S')"
echo "Каталог:        ${BACKUP_DIR}"
echo "Хранить дней:   ${RETENTION_DAYS}"
echo "============================================================"

DELETED=0
FAILED=0

# Ищем только прямые подкаталоги BACKUP_DIR, имя которых — метка времени.
# -maxdepth 1 / -mindepth 1  → не заходим вглубь (data/, base.tar.gz и т.п.)
# -type d                    → только каталоги
# ! -type l                  → не симлинки
while IFS= read -r -d '' dir; do
    name="$(basename "$dir")"

    # Дополнительная страховка по регулярному выражению
    if [[ ! "$name" =~ ^[0-9]{8}T[0-9]{4}$ ]]; then
        echo "ПРОПУСК (не похоже на метку времени): $dir"
        continue
    fi

    if rm -rf -- "$dir"; then
        echo "УДАЛЁН: $dir"
        DELETED=$((DELETED + 1))
    else
        echo "ОШИБКА УДАЛЕНИЯ: $dir" >&2
        FAILED=$((FAILED + 1))
    fi
done < <(find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d ! -type l -mtime +"$RETENTION_DAYS" -print0)

echo "------------------------------------------------------------"
echo "Удалено каталогов:   ${DELETED}"
echo "Ошибок при удалении: ${FAILED}"
echo "Завершено: $(date '+%Y-%m-%d %H:%M:%S')"
