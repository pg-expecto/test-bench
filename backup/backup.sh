#!/usr/bin/env bash
#
# Создание базовой или инкрементальной (PostgreSQL 17+) резервной копии.
# Параметры читаются из backup.ini рядом со скриптом.
#
# Структура каталогов:
#   <backup_dir>/full_YYYYMMDDTHH24MI/          — начало цепочки (полный)
#       ├── backup.log
#       ├── data/                                — --pgdata pg_basebackup
#       │   ├── backup_manifest
#       │   └── ...
#       └── inc_YYYYMMDDTHH24MI/                — инкремент (внутри цепочки)
#           ├── backup.log
#           └── data/
#               ├── backup_manifest
#               └── ...
#
# Цепочка живёт chain-retention-days дней от даты полного бэкапа.
# После этого создаётся новый full_*, старую цепочку удалит cleanup_backups.sh.
#
set -euo pipefail

# ---------- 1. Пути ----------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INI_FILE="${SCRIPT_DIR}/backup.ini"

# PostgreSQL-утилиты могут находиться в каталоге, отсутствующем в PATH
# (Debian/Ubuntu: /usr/lib/postgresql/<ver>/bin, RHEL/PGDG: /usr/pgsql-<ver>/bin).
# Ищем и добавляем, чтобы pg_verifybackup/pg_combinebackup были доступны.
for pgbin in /usr/lib/postgresql/*/bin /usr/pgsql-*/bin; do
    if [[ -d "$pgbin" && -x "$pgbin/pg_verifybackup" ]]; then
        export PATH="${pgbin}:${PATH}"
        break
    fi
done

# ---------- 2. Значения по умолчанию ----------
BACKUP_DIR="/backup/pg_backup"
FORMAT="plain"
WRITE_RECOVERY_CONF="false"
TARGET="client"
WAL_METHOD="stream"
GZIP="false"
LABEL="CURRENT_DATE"
PROGRESS="true"
VERBOSE="true"
HOST="localhost"
PORT="5432"
CHAIN_RETENTION_DAYS="7"
MANIFEST_CHECKSUMS="CRC32C"

# ---------- 3. Проверка ini-файла ----------
if [[ ! -f "$INI_FILE" ]]; then
    echo "ОШИБКА: файл конфигурации ${INI_FILE} не найден." >&2
    exit 1
fi

# ---------- 4. Чтение ini-файла ----------
while IFS='=' read -r key value || [[ -n "$key" ]]; do
    key="$(echo "$key" | xargs)"
    [[ -z "$key" || "$key" == \#* || "$key" == \;* ]] && continue

    value="${value%%#*}"
    value="${value%%;*}"
    value="$(echo "$value" | xargs)"
    key="${key//-/_}"

    case "$key" in
        backup_dir)           BACKUP_DIR="$value" ;;
        format)               FORMAT="$value" ;;
        write_recovery_conf)  WRITE_RECOVERY_CONF="$value" ;;
        target)               TARGET="$value" ;;
        wal_method)           WAL_METHOD="$value" ;;
        gzip)                 GZIP="$value" ;;
        label)                LABEL="$value" ;;
        progress)             PROGRESS="$value" ;;
        verbose)              VERBOSE="$value" ;;
        host)                 HOST="$value" ;;
        port)                 PORT="$value" ;;
        chain_retention_days) CHAIN_RETENTION_DAYS="$value" ;;
        manifest_checksums)   MANIFEST_CHECKSUMS="$value" ;;
        *)                    echo "ПРЕДУПРЕЖДЕНИЕ: неизвестный параметр «${key}»" >&2 ;;
    esac
done < "$INI_FILE"

# ---------- 5. Валидация ----------
# PG17+: инкрементальная цепочка возможна только в plain-формате.
if [[ "$FORMAT" != "plain" ]]; then
    echo "ОШИБКА: для инкрементальных бэкапов PG17+ требуется format = plain." >&2
    echo "        Установите в backup.ini: format = plain, gzip = false." >&2
    exit 1
fi

if [[ "$GZIP" == "true" ]]; then
    echo "ПРЕДУПРЕЖДЕНИЕ: gzip=true игнорируется в plain-формате." >&2
fi

mkdir -p "$BACKUP_DIR"

# ---------- 6. Выбор операции: full или inc ----------
BACKUP_TIMESTAMP="$(date '+%Y%m%dT%H%M')"

# Последняя цепочка (по имени full_YYYYMMDDTHH24MI — сортируется лексикографически)
LATEST_CHAIN="$(ls -1d "$BACKUP_DIR"/full_* 2>/dev/null | sort | tail -1 || true)"

NEED_FULL=0
CHAIN_EXPIRED=0

if [[ -z "$LATEST_CHAIN" ]]; then
    echo "Активная цепочка не найдена — будет создан полный бэкап."
    NEED_FULL=1
else
    # Возраст цепочки определяем по mtime манифеста полного бэкапа
    # (создание подкаталогов inc_* обновляет mtime самого full_*, поэтому
    #  mtime каталога использовать нельзя).
    FULL_MANIFEST="${LATEST_CHAIN}/data/backup_manifest"
    if [[ ! -f "$FULL_MANIFEST" ]]; then
        echo "ВНИМАНИЕ: в цепочке ${LATEST_CHAIN} нет backup_manifest — цепочка невалидна, создаётся новый полный."
        NEED_FULL=1
        CHAIN_EXPIRED=1
    elif [[ -n "$(find "$FULL_MANIFEST" -mtime +"$CHAIN_RETENTION_DAYS" 2>/dev/null)" ]]; then
        echo "Цепочка ${LATEST_CHAIN} старше ${CHAIN_RETENTION_DAYS} дней — создаётся новый полный."
        NEED_FULL=1
        CHAIN_EXPIRED=1
    fi
fi

# ---------- 7. Формирование путей ----------
if [[ "$NEED_FULL" -eq 1 ]]; then
    OPERATION="full"
    BACKUP_PATH="${BACKUP_DIR}/full_${BACKUP_TIMESTAMP}"
    PGBASEBACKUP_TARGET="${BACKUP_PATH}/data"
    PREV_MANIFEST=""
    CHAIN_ROOT="$BACKUP_PATH"
else
    OPERATION="incremental"
    CHAIN_ROOT="$LATEST_CHAIN"
    # Последний бэкап в цепочке: последний inc_* или сам full, если инкрементов ещё нет
    LAST_INC="$(find "$CHAIN_ROOT" -maxdepth 1 -type d -name 'inc_*' 2>/dev/null | sort | tail -1 || true)"
    if [[ -z "$LAST_INC" ]]; then
        PREV_MANIFEST="${CHAIN_ROOT}/data/backup_manifest"
    else
        PREV_MANIFEST="${LAST_INC}/data/backup_manifest"
    fi

    if [[ ! -f "$PREV_MANIFEST" ]]; then
        echo "ОШИБКА: не найден backup_manifest предыдущего бэкапа: ${PREV_MANIFEST}" >&2
        echo "        Цепочка повреждена — удалите ${CHAIN_ROOT} и повторите запуск для создания нового full." >&2
        exit 1
    fi

    BACKUP_PATH="${CHAIN_ROOT}/inc_${BACKUP_TIMESTAMP}"
    PGBASEBACKUP_TARGET="${BACKUP_PATH}/data"
fi

# Защита от повторного запуска в ту же минуту
if [[ -d "$BACKUP_PATH" && -n "$(ls -A "$BACKUP_PATH" 2>/dev/null)" ]]; then
    echo "ОШИБКА: каталог ${BACKUP_PATH} уже существует и не пуст." >&2
    exit 1
fi
mkdir -p "$BACKUP_PATH"

# ---------- 8. Перенаправление в лог ----------
LOG_FILE="${BACKUP_PATH}/backup.log"
exec > >(tee -a "$LOG_FILE") 2>&1

echo "============================================================"
echo "Тип бэкапа:              ${OPERATION}"
echo "Запуск:                  $(date '+%Y-%m-%d %H:%M:%S')"
echo "Используется ini-файл:   ${INI_FILE}"
echo "Цепочка:                 ${CHAIN_ROOT}"
echo "Результирующий каталог:  ${BACKUP_PATH}"
echo "Лог-файл:                ${LOG_FILE}"
[[ -n "$PREV_MANIFEST" ]] && echo "Манифест-предок:         ${PREV_MANIFEST}"
echo "Ретеншен цепочки (дней): ${CHAIN_RETENTION_DAYS}"
echo "============================================================"

# ---------- 9. Сборка аргументов pg_basebackup ----------
if [[ "$LABEL" == "CURRENT_DATE" ]]; then
    LABEL="$BACKUP_TIMESTAMP"
fi

ARGS=(
    --pgdata="$PGBASEBACKUP_TARGET"
    --format="$FORMAT"
    --target="$TARGET"
    --wal-method="$WAL_METHOD"
    --label="$LABEL"
    --port="$PORT"
    --manifest-checksums="$MANIFEST_CHECKSUMS"
)

# Unix-сокет → --host не передаём
if [[ "$HOST" != /* ]]; then
    ARGS+=(--host="$HOST")
fi

# Страховка от зависания на пароле
ARGS+=(--no-password)

# Булевы флаги
[[ "$WRITE_RECOVERY_CONF" == "true" ]] && ARGS+=(--write-recovery-conf)
[[ "$PROGRESS" == "true" ]] && ARGS+=(--progress)
[[ "$VERBOSE" == "true" ]] && ARGS+=(--verbose)

# Инкремент: указываем манифест предка
if [[ "$OPERATION" == "incremental" ]]; then
    ARGS+=(--incremental="$PREV_MANIFEST")
fi

echo "Выполняется команда:"
echo "pg_basebackup ${ARGS[*]}"
echo "------------------------------------------------------------"

# ---------- 10. Запуск pg_basebackup ----------
if ! pg_basebackup "${ARGS[@]}"; then
    EXIT_CODE=$?
    echo "------------------------------------------------------------"
    echo "ОШИБКА: pg_basebackup завершился с кодом ${EXIT_CODE} в $(date '+%Y-%m-%d %H:%M:%S')" >&2
    exit "$EXIT_CODE"
fi

echo "------------------------------------------------------------"
echo "pg_basebackup завершён УСПЕШНО в $(date '+%Y-%m-%d %H:%M:%S')"

# ---------- 11. Верификация ----------
echo "------------------------------------------------------------"
echo "Верификация через pg_verifybackup..."

VERIFY_ARGS=()
if [[ "$OPERATION" == "full" ]]; then
    # Полный бэкап проверяется напрямую
    if pg_verifybackup "$PGBASEBACKUP_TARGET"; then
        echo "pg_verifybackup: УСПЕШНО"
    else
        echo "ВНИМАНИЕ: pg_verifybackup сообщил о проблемах" >&2
        exit 1
    fi
else
    # Инкрементальный: перечисляем манифесты предков от старейшего к новейшему
    if [[ -f "${CHAIN_ROOT}/data/backup_manifest" ]]; then
        VERIFY_ARGS+=(-i "${CHAIN_ROOT}/data/backup_manifest")
    fi

    while IFS= read -r inc_dir; do
        if [[ "$inc_dir" == "$BACKUP_PATH" ]]; then
            break
        fi
        if [[ -f "${inc_dir}/data/backup_manifest" ]]; then
            VERIFY_ARGS+=(-i "${inc_dir}/data/backup_manifest")
        fi
    done < <(find "$CHAIN_ROOT" -maxdepth 1 -type d -name 'inc_*' | sort)

    if pg_verifybackup "${VERIFY_ARGS[@]}" "$PGBASEBACKUP_TARGET"; then
        echo "pg_verifybackup: УСПЕШНО"
    else
        echo "ВНИМАНИЕ: pg_verifybackup сообщил о проблемах" >&2
        exit 1
    fi
fi

echo "------------------------------------------------------------"
echo "Результат: ${BACKUP_PATH}"
if [[ "$CHAIN_EXPIRED" -eq 1 && -n "$LATEST_CHAIN" ]]; then
    echo "Старая цепочка (${LATEST_CHAIN}) может быть удалена после успешной проверки новой."
fi
exit 0
