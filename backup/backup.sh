#!/usr/bin/env bash
#
# Создание базовой резервной копии кластера PostgreSQL с помощью pg_basebackup.
# Параметры читаются из backup.ini, находящегося в папке скрипта.
# Файлы резервной копии размещаются в подкаталоге backup_dir с меткой
# времени в формате YYYYMMDDTHH24MI (например, 20261214T1145).
# Протокол работы выводится в /backup/pg_backup/backup.log
#
set -euo pipefail

# ---------- 1. Определение путей ----------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INI_FILE="${SCRIPT_DIR}/backup.ini"
LOG_FILE="/backup/pg_backup/backup.log"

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
# Поддерживаются строки вида ключ = значение, комментарии (# или ;) игнорируются.
while IFS='=' read -r key value || [[ -n "$key" ]]; do
    # Удаляем ведущие/замыкающие пробелы у ключа
    key="$(echo "$key" | xargs)"
    # Пропускаем пустые строки и комментарии
    [[ -z "$key" || "$key" == \#* || "$key" == \;* ]] && continue

    # Удаляем комментарий после значения и обрезаем пробелы
    value="${value%%#*}"
    value="${value%%;*}"
    value="$(echo "$value" | xargs)"

    # Приводим ключ к имени переменной bash (дефисы → подчёркивания)
    key="${key//-/_}"

    # Присваиваем значение соответствующей переменной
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

# ---------- 5. Подготовка каталогов и лога ----------
# Создаём каталог для резервных копий и лога (если его нет)
mkdir -p "$BACKUP_DIR"

# Перенаправляем весь вывод скрипта и pg_basebackup в лог-файл
# (и дублируем в консоль, чтобы видеть прогресс при ручном запуске)
exec > >(tee -a "$LOG_FILE") 2>&1

# ---------- 6. Формирование подкаталога текущего запуска ----------
# Формат: YYYYMMDDTHH24MI (год, месяц, день, 'T', часы, минуты)
BACKUP_TIMESTAMP="$(date '+%Y%m%dT%H%M')"
BACKUP_PATH="${BACKUP_DIR}/${BACKUP_TIMESTAMP}"

# Защита от повторного запуска в ту же минуту:
# pg_basebackup требует пустой каталог в --pgdata.
if [[ -d "$BACKUP_PATH" && -n "$(ls -A "$BACKUP_PATH" 2>/dev/null)" ]]; then
    echo "ОШИБКА: каталог ${BACKUP_PATH} уже существует и не пуст."
    echo "        Возможно, резервное копирование уже выполнялось в эту минуту."
    exit 1
fi
mkdir -p "$BACKUP_PATH"

echo "============================================================"
echo "Запуск резервного копирования: $(date '+%Y-%m-%d %H:%M:%S')"
echo "Используется ini-файл: $INI_FILE"
echo "Каталог резервной копии: $BACKUP_PATH"
echo "Лог-файл: $LOG_FILE"
echo "============================================================"

# ---------- 7. Разворачиваем метку CURRENT_DATE ----------
if [[ "$LABEL" == "CURRENT_DATE" ]]; then
    LABEL="$BACKUP_TIMESTAMP"
fi

# ---------- 8. Формирование аргументов pg_basebackup ----------
ARGS=(
    --pgdata="$BACKUP_PATH"
    --format="$FORMAT"
    --target="$TARGET"
    --wal-method="$WAL_METHOD"
    --label="$LABEL"
    --port="$PORT"
)

# Добавляем --host только если это не путь к сокету.
# При host=/var/run/postgresql (и подобных) pg_basebackup подключается
# через Unix-сокет и использует peer-аутентификацию без пароля.
if [[ "$HOST" != /* ]]; then
    ARGS+=(--host="$HOST")
fi

# Страховка: не ждать ввода пароля. Если аутентификация без пароля
# не настроена (peer / .pgpass / trust), скрипт сразу завершится с ошибкой.
ARGS+=(--no-password)

# Булевы опции: добавляем флаг, только если значение true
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
