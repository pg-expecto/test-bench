#!/usr/bin/env bash
#
# Создание базовой резервной копии кластера PostgreSQL с помощью pg_basebackup.
# Параметры читаются из backup.ini, находящегося в папке скрипта.
#
# Структура каталога резервной копии (на каждый запуск):
#   <backup_dir>/<YYYYMMDDTHH24MI>/
#       ├── backup.log          — протокол работы текущего запуска
#       └── data/                — файлы базовой копии (--pgdata)
#           ├── base.tar.gz
#           └── pg_wal.tar.gz
#
set -euo pipefail

# ---------- 1. Определение путей ----------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INI_FILE="${SCRIPT_DIR}/backup.ini"

# ---------- 2. Значения по умолчанию ----------
BACKUP_DIR="/backup/pg_backup"
FORMAT="tar"
WRITE_RECOVERY_CONF="false"
TARGET="client"
WAL_METHOD="stream"
GZIP="true"
LABEL="CURRENT_DATE"
PROGRESS="true"
VERBOSE="true"
HOST="localhost"
PORT="5432"

# ---------- 3. Проверка наличия ini-файла ----------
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
        backup_dir)          BACKUP_DIR="$value" ;;
        format)              FORMAT="$value" ;;
        write_recovery_conf) WRITE_RECOVERY_CONF="$value" ;;
        target)              TARGET="$value" ;;
        wal_method)          WAL_METHOD="$value" ;;
        gzip)                GZIP="$value" ;;
        label)               LABEL="$value" ;;
        progress)            PROGRESS="$value" ;;
        verbose)             VERBOSE="$value" ;;
        host)                HOST="$value" ;;
        port)                PORT="$value" ;;
        *)                   echo "ПРЕДУПРЕЖДЕНИЕ: неизвестный параметр «${key}» в ${INI_FILE}" >&2 ;;
    esac
done < "$INI_FILE"

# ---------- 5. Формирование результирующего каталога ----------
# Метка времени: YYYYMMDDTHH24MI (например, 20261214T1201)
BACKUP_TIMESTAMP="$(date '+%Y%m%dT%H%M')"
BACKUP_PATH="${BACKUP_DIR}/${BACKUP_TIMESTAMP}"

# Подкаталог для файлов pg_basebackup. В tar-режиме pg_basebackup
# требует, чтобы --pgdata указывал на ПУСТОЙ каталог, поэтому лог
# и файлы копии разделены: лог — в корне BACKUP_PATH, файлы — в data/.
PGBASEBACKUP_TARGET="${BACKUP_PATH}/data"
LOG_FILE="${BACKUP_PATH}/backup.log"

# Защита от повторного запуска в ту же минуту: если каталог уже существует
# и не пуст — завершаемся с понятной ошибкой, не трогая pg_basebackup.
if [[ -d "$BACKUP_PATH" && -n "$(ls -A "$BACKUP_PATH" 2>/dev/null)" ]]; then
    echo "ОШИБКА: каталог ${BACKUP_PATH} уже существует и не пуст." >&2
    echo "        Возможно, резервное копирование уже выполнялось в эту минуту." >&2
    exit 1
fi

# Создаём результирующий каталог (родительские каталоги — тоже)
mkdir -p "$BACKUP_PATH"

# ---------- 6. Перенаправление вывода в лог-файл текущего запуска ----------
exec > >(tee -a "$LOG_FILE") 2>&1

echo "============================================================"
echo "Запуск резервного копирования: $(date '+%Y-%m-%d %H:%M:%S')"
echo "Используется ini-файл: $INI_FILE"
echo "Результирующий каталог: $BACKUP_PATH"
echo "Каталог для файлов копии (--pgdata): $PGBASEBACKUP_TARGET"
echo "Лог-файл: $LOG_FILE"
echo "============================================================"

# ---------- 7. Разворачиваем метку CURRENT_DATE ----------
if [[ "$LABEL" == "CURRENT_DATE" ]]; then
    LABEL="$BACKUP_TIMESTAMP"
fi

# ---------- 8. Формирование аргументов pg_basebackup ----------
ARGS=(
    --pgdata="$PGBASEBACKUP_TARGET"
    --format="$FORMAT"
    --target="$TARGET"
    --wal-method="$WAL_METHOD"
    --label="$LABEL"
    --port="$PORT"
)

# Если host — путь к сокету (например, /var/run/postgresql),
# pg_basebackup подключается через Unix-сокет (peer-аутентификация без пароля).
if [[ "$HOST" != /* ]]; then
    ARGS+=(--host="$HOST")
fi

# Страховка от зависания на запросе пароля.
ARGS+=(--no-password)

# Булевы опции: флаг добавляется только при значении true
[[ "$WRITE_RECOVERY_CONF" == "true" ]] && ARGS+=(--write-recovery-conf)
[[ "$GZIP" == "true" ]] && ARGS+=(--gzip)
[[ "$PROGRESS" == "true" ]] && ARGS+=(--progress)
[[ "$VERBOSE" == "true" ]] && ARGS+=(--verbose)

# ---------- 9. Вывод итоговой команды (для аудита) ----------
echo "Выполняется команда:"
echo "pg_basebackup ${ARGS[*]}"
echo "------------------------------------------------------------"

# ---------- 10. Запуск pg_basebackup ----------
if pg_basebackup "${ARGS[@]}"; then
    echo "------------------------------------------------------------"
    echo "Резервное копирование УСПЕШНО завершено: $(date '+%Y-%m-%d %H:%M:%S')"
    echo "Результат: ${BACKUP_PATH}"
    exit 0
else
    EXIT_CODE=$?
    echo "------------------------------------------------------------"
    echo "ОШИБКА: pg_basebackup завершился с кодом ${EXIT_CODE} в $(date '+%Y-%m-%d %H:%M:%S')" >&2
    exit "$EXIT_CODE"
fi
