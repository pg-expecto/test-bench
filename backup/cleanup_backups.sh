#!/usr/bin/env bash
#
# Удаление цепочек резервных копий (full_* с вложенными inc_*),
# начатых более RETENTION_DAYS дней назад.
#
# Удаляется ТОЛЬКО каталог full_* — все вложенные inc_* уходят вместе с ним.
# Возраст определяется по дате в имени full_YYYYMMDDTHH24MI.
#
set -euo pipefail

BACKUP_DIR="/backup/pg_backup"
RETENTION_DAYS=7
LOG_FILE="${BACKUP_DIR}/cleanup.log"

if [[ ! -d "$BACKUP_DIR" ]]; then
    echo "ОШИБКА: каталог ${BACKUP_DIR} не существует." >&2
    exit 1
fi

exec > >(tee -a "$LOG_FILE") 2>&1

echo "============================================================"
echo "Запуск очистки: $(date '+%Y-%m-%d %H:%M:%S')"
echo "Каталог:        ${BACKUP_DIR}"
echo "Хранить дней:   ${RETENTION_DAYS}"
echo "============================================================"

DELETED=0
KEPT=0
NOW_EPOCH="$(date +%s)"
CUTOFF_EPOCH=$(( NOW_EPOCH - RETENTION_DAYS * 86400 ))

while IFS= read -r chain_dir; do
    name="$(basename "$chain_dir")"

    # Строгая проверка формата: full_YYYYMMDDTHH24MI
    if [[ ! "$name" =~ ^full_[0-9]{8}T[0-9]{4}$ ]]; then
        echo "ПРОПУСК (не похоже на full_*): $chain_dir"
        continue
    fi

    # Извлекаем дату/время из имени: full_YYYYMMDDTHH24MI → YYYYMMDD HH:MI
    stamp="${name#full_}"
    date_part="${stamp:0:8}"      # YYYYMMDD
    time_part="${stamp:9:2}:${stamp:11:2}"   # HH:MI
    chain_epoch="$(date -d "${date_part:0:4}-${date_part:4:2}-${date_part:6:2} ${time_part}" +%s 2>/dev/null || echo 0)"

    if [[ "$chain_epoch" -eq 0 ]]; then
        echo "ПРОПУСК (не удалось разобрать дату): $chain_dir"
        continue
    fi

    if [[ "$chain_epoch" -lt "$CUTOFF_EPOCH" ]]; then
        if rm -rf -- "$chain_dir"; then
            echo "УДАЛЕНА ЦЕПОЧКА: $chain_dir"
            DELETED=$((DELETED + 1))
        else
            echo "ОШИБКА УДАЛЕНИЯ: $chain_dir" >&2
        fi
    else
        KEPT=$((KEPT + 1))
    fi
done < <(find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d -name 'full_*' ! -type l -print0 | sort -z)

echo "------------------------------------------------------------"
echo "Удалено цепочек:    ${DELETED}"
echo "Оставлено цепочек:  ${KEPT}"
echo "Завершено: $(date '+%Y-%m-%d %H:%M:%S')"
