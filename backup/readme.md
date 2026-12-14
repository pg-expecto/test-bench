# Скрипт для резервного копирования 

bash-скрипт, который читает параметры из файла `backup.ini`, расположенного в той же папке, что и сам скрипт, и выполняет `pg_basebackup` в соответствии с документацией PostgreSQL 19. Все сообщения скрипта и утилиты направляются в лог-файл `/backup/pg_backup/backup.log`.

### Структура файлов
```
/ваша/папка/
├── backup.sh
└── backup.ini
```

### Содержимое `backup.ini` (пример по умолчанию)
```ini
backup_dir = /backup/pg_backup
format = tar
write-recovery-conf = false
target = client
wal-method = stream
gzip = true
label = CURRENT_DATE
progress = true
verbose = true
host = localhost
port = 5432
```

### Скрипт `backup.sh`
```bash
#!/usr/bin/env bash
#
# Создание базовой резервной копии кластера PostgreSQL с помощью pg_basebackup.
# Параметры читаются из backup.ini, находящегося в папке скрипта.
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
# Создаём каталог для резервных копий (если его нет)
mkdir -p "$BACKUP_DIR"

# Перенаправляем весь вывод скрипта и pg_basebackup в лог-файл
# (и дублируем в консоль, чтобы видеть прогресс при ручном запуске)
exec > >(tee -a "$LOG_FILE") 2>&1

echo "============================================================"
echo "Запуск резервного копирования: $(date '+%Y-%m-%d %H:%M:%S')"
echo "Используется ini-файл: $INI_FILE"
echo "Каталог резервной копии: $BACKUP_DIR"
echo "Лог-файл: $LOG_FILE"
echo "============================================================"

# ---------- 6. Формирование аргументов pg_basebackup ----------
ARGS=(
    --pgdata="$BACKUP_DIR"
    --format="$FORMAT"
    --target="$TARGET"
    --wal-method="$WAL_METHOD"
    --label="$LABEL"
    --host="$HOST"
    --port="$PORT"
)

# Булевы опции: добавляем флаг, только если значение true
[[ "$WRITE_RECOVERY_CONF" == "true" ]] && ARGS+=(--write-recovery-conf)
[[ "$GZIP" == "true" ]] && ARGS+=(--gzip)
[[ "$PROGRESS" == "true" ]] && ARGS+=(--progress)
[[ "$VERBOSE" == "true" ]] && ARGS+=(--verbose)

# Если метка CURRENT_DATE — заменяем на текущую дату и время
if [[ "$LABEL" == "CURRENT_DATE" ]]; then
    LABEL="$(date '+%Y%m%d_%H%M%S')"
    # Обновляем аргумент --label в массиве
    for i in "${!ARGS[@]}"; do
        if [[ "${ARGS[$i]}" == --label=* ]]; then
            ARGS[$i]="--label=$LABEL"
            break
        fi
    done
fi

# ---------- 7. Вывод итоговой команды (для аудита) ----------
echo "Выполняется команда:"
echo "pg_basebackup ${ARGS[*]}"
echo "------------------------------------------------------------"

# ---------- 8. Запуск pg_basebackup ----------
if pg_basebackup "${ARGS[@]}"; then
    echo "------------------------------------------------------------"
    echo "Резервное копирование УСПЕШНО завершено: $(date '+%Y-%m-%d %H:%M:%S')"
    exit 0
else
    EXIT_CODE=$?
    echo "------------------------------------------------------------"
    echo "ОШИБКА: pg_basebackup завершился с кодом ${EXIT_CODE} в $(date '+%Y-%m-%d %H:%M:%S')" >&2
    exit "$EXIT_CODE"
fi
```

### Ключевые особенности реализации

1. **Чтение ini-файла**  
   Скрипт построчно разбирает `backup.ini`, игнорируя комментарии (`#` и `;`) и пустые строки. Ключи с дефисами (например, `write-recovery-conf`) преобразуются в имена переменных Bash (`write_recovery_conf`).

2. **Соответствие параметрам `pg_basebackup`**  
   - `backup_dir` → `--pgdata`  
   - `format` → `--format`  
   - `write-recovery-conf` → `--write-recovery-conf` (добавляется только при `true`)  
   - `target` → `--target`  
   - `wal-method` → `--wal-method`  
   - `gzip` → `--gzip` (только для `tar`)  
   - `label` → `--label`  
   - `progress` → `--progress`  
   - `verbose` → `--verbose`  
   - `host` → `--host`  
   - `port` → `--port`

3. **Логирование**  
   Весь вывод (сообщения скрипта, прогресс и ошибки `pg_basebackup`) направляется в `/backup/pg_backup/backup.log` через `exec > >(tee -a "$LOG_FILE") 2>&1`. Это позволяет одновременно видеть процесс в консоли и сохранять полный протокол в файле.

4. **Обработка метки `CURRENT_DATE`**  
   Если в `backup.ini` указано `label = CURRENT_DATE`, скрипт автоматически подставляет текущую дату и время в формате `ГГГГММДД_ЧЧММСС`, как и предполагалось в комментарии к примеру.

5. **Проверки и завершение**  
   Скрипт проверяет наличие `backup.ini`, создаёт каталог для резервных копий и возвращает код завершения `pg_basebackup`, что удобно для использования в системах мониторинга и cron.

### Запуск
```bash
chmod +x backup.sh
./backup.sh
```

После выполнения в каталоге `/backup/pg_backup` появятся файлы резервной копии (например, `base.tar.gz` и `pg_wal.tar.gz` при `format=tar` и `gzip=true`), а в `backup.log` — полный протокол работы.
