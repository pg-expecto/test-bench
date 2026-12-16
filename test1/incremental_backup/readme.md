# Инкрементальное резервное копирование PostgreSQL 17+

Playbook настраивает цепочки «полный + ежедневные инкременты» с использованием
`pg_basebackup`, `pg_verifybackup` и `pg_combinebackup`, а также размещает
скрипты `backup.sh`, `cleanup_backups.sh`, `verify_chain.sh` и настраивает cron.

## Требования

- PostgreSQL 17+ на целевых хостах
- Роль PostgreSQL с правами `REPLICATION` + `LOGIN` (по умолчанию `postgres`)
- Настроенная аутентификация без пароля (`.pgpass`) для пользователя `postgres`

# backup.sh — резервное копирование PostgreSQL 17+

Скрипт для создания **полных** и **инкрементальных** резервных копий PostgreSQL
версии {{ pg_version }} и выше с использованием встроенных утилит
`pg_basebackup`, `pg_verifybackup` и `pg_combinebackup`.

Поддерживает две модели работы:

- **Автоматический режим** — при каждом запуске определяет, что нужно сделать:
  создать полный бэкап (если активной цепочки нет) или инкрементальный
  (если цепочка существует).
- **Принудительный полный бэкап** — запуск новой цепочки резервных копий
  по команде оператора или через маркерный файл.

---

## Содержание

- [Требования](#требования)
- [Установка и конфигурация](#установка-и-конфигурация)
- [Способы запуска](#способы-запуска)
- [Логика работы](#логика-работы)
- [Структура каталогов](#структура-каталогов)
- [Переменные и параметры](#переменные-и-параметры)
- [Логирование и коды возврата](#логирование-и-коды-возврата)
- [Примеры](#примеры)
- [Диагностика и устранение проблем](#диагностика-и-устранение-проблем)
- [Ограничения и известные особенности](#ограничения-и-известные-особенности)

---

## Требования

### На стороне сервера PostgreSQL

| Параметр | Значение | Зачем |
|---|---|---|
| `wal_level` | `replica` или `logical` | Минимальный уровень для потоковой репликации |
| `summarize_wal` | `on` | **Обязательно** для инкрементальных бэкапов |
| `wal_summary_keep_time` | `10d` (по умолчанию) | Должен превышать максимальный интервал между full и инкрементами |
| `max_wal_senders` | ≥ 1 | Для потоковой передачи WAL |
| Пользователь репликации | с правом `REPLICATION` | Для подключения `pg_basebackup` |

### На стороне клиента (где выполняется скрипт)

- Bash ≥ 4.0
- Утилиты PostgreSQL {{ pg_version }} в одном из каталогов:
  - `/usr/lib/postgresql/{{ pg_version }}/bin` (Debian/Ubuntu)
  - `/usr/pgsql-{{ pg_version }}/bin` (RHEL/CentOS)
- `pg_basebackup`, `pg_verifybackup`, `pg_combinebackup`
- Файл `backup.ini` в каталоге `{{ pg_scripts_dir }}`

---

## Установка и конфигурация

### Шаблонизация

Скрипт распространяется как Jinja2-шаблон `backup.sh.j2`. Перед установкой
подставляются переменные:

| Переменная | Назначение | Пример |
|---|---|---|
| `pg_version` | Мажорная версия PostgreSQL | `17` |
| `pg_scripts_dir` | Каталог со скриптами и `backup.ini` | `/postgres/scripts` |
| `pg_backup_dir` | Корневой каталог резервных копий | `/backup/pg_backup` |
| `pg_port` | Порт PostgreSQL | `5432` |
| `pg_replication_user` | Пользователь репликации | `replicator` |
| `pg_data_dir` | Каталог данных PostgreSQL (PGDATA) | `/var/lib/postgresql/17/main` |
| `backup_manifest_checksums` | Тип контрольных сумм манифеста | `CRC32C` |
| `backup_chain_retention_days` | Срок хранения цепочек (зарезервировано) | `30` |

### Файл `backup.ini`

Подключается через `source` и должен содержать как минимум переменные
подключения (например, `PGPASSWORD` или `.pgpass`-совместимые настройки).
Формат — обычный shell-скрипт.

---

## Способы запуска

| Способ | Команда | Назначение |
|---|---|---|
| Автоматический | `backup.sh` | Full при отсутствии цепочки, иначе incremental |
| Полный (флаг) | `backup.sh --full` или `backup.sh -f` | Принудительный full, новая цепочка |
| Полный (синоним) | `backup.sh --new-chain` | То же самое |
| Полный (env) | `FORCE_FULL=1 backup.sh` | Удобно для cron/systemd |
| Полный (маркер) | `touch $BACKUP_ROOT/.force_full && backup.sh` | Отложенный запуск, автоматизация |
| Справка | `backup.sh --help` | Краткая справка по использованию |

### Приоритет источников `FORCE_FULL`

1. Аргумент командной строки (`--full`)
2. Переменная окружения (`FORCE_FULL=1`)
3. Маркерный файл (`$BACKUP_ROOT/.force_full`)

Если сработал любой из них — создаётся полный бэкап, и в логе фиксируется
**источник** принудительного запуска (для аудита).

Маркерный файл **удаляется автоматически** только после успешного
завершения полного бэкапа и его верификации. Если бэкап упал — маркер
остаётся, и следующий запуск повторит попытку.

---

## Логика работы

### Общая схема

```
┌───────────────────────────────────────────────────────────────┐
│ 1. Разбор аргументов (--full / --help / неизвестные)          │
│ 2. source backup.ini                                          │
│ 3. Определение PG_BIN (Debian или RHEL путь)                  │
│ 4. Проверка FORCE_FULL (аргумент → env → маркер)              │
│ 5. Очистка временных файлов конфигурации в PGDATA             │
│ 6. Поиск активной цепочки (find_active_chain)                 │
│ 7. Ветвление:                                                 │
│      ├─ FORCE_FULL=1 или цепочка не найдена → FULL            │
│      └─ иначе                              → INCREMENTAL      │
│ 8. pg_verifybackup (верификация)                              │
│ 9. Удаление маркера (если был использован и бэкап успешен)    │
│ 10. Итоговое логирование                                      │
└───────────────────────────────────────────────────────────────┘
```

### Поиск активной цепочки (`find_active_chain`)

Функция ищет в `$BACKUP_ROOT` каталоги `full_*` и сортирует их по убыванию
имени (благодаря формату `full_YYYYMMDDTHHMM`, сортировка по имени равна
сортировке по времени). Возвращается **первый** каталог, в котором
присутствует файл `data/backup_manifest` — это признак того, что полный
бэкап не пустой и не был повреждён.

> **Важно.** Если полный бэкап `full_XXXX` был удалён (например, из-за
> retention-политики), но остались его инкременты — при следующем запуске
> скрипт создаст **новый** полный бэкап. Инкременты «осиротевшей» цепочки
> без манифеста не используются.

### Полный бэкап (`backup_type=full`)

Выполняется командой:

```bash
pg_basebackup \
    --pgdata="$BACKUP_ROOT/full_${BACKUP_TIMESTAMP}/data" \
    --format=plain \
    --target=client \
    --wal-method=stream \
    --label="$BACKUP_TIMESTAMP" \
    --port="$PGPORT" \
    --manifest-checksums="CRC32C" \
    --no-password --progress --verbose
```

Особенности:

- `--format=plain` — данные в обычных файлах, без tar-упаковки
  (требуется для `pg_combinebackup` при восстановлении).
- `--wal-method=stream` — WAL передаётся по отдельному соединению во время
  бэкапа (не через `archive_command`).
- `--manifest-checksums` — алгоритм контрольных сумм в `backup_manifest`
  (используется `pg_verifybackup`).
- `--no-password` — пароль берётся из `.pgpass` или `PGPASSWORD` в `backup.ini`.

### Инкрементальный бэкап (`backup_type=incremental`)

Выполняется командой:

```bash
pg_basebackup \
    --pgdata="$ACTIVE_CHAIN/inc_${BACKUP_TIMESTAMP}/data" \
    --incremental="$ACTIVE_CHAIN/data/backup_manifest" \
    --format=plain --target=client --wal-method=stream \
    --label="$BACKUP_TIMESTAMP" --port="$PGPORT" \
    --manifest-checksums="CRC32C" \
    --no-password --progress --verbose
```

Ключевой параметр — `--incremental=<путь к манифесту предыдущего бэкапа>`.
PostgreSQL сравнивает текущее состояние блоков с состоянием, зафиксированным
в манифесте, и передаёт только изменившиеся 8-килобайтные блоки.

> **Зависимость от WAL-суммаризации.** Для инкрементального бэкапа сервер
> должен иметь **файлы WAL-сводок** (`pg_wal/summaries/*`), покрывающие
> диапазон от LSN начала базового бэкапа до текущего LSN. Если сводок нет
> или они неполные — `pg_basebackup` завершится ошибкой
> `WAL summaries are required ... but the summaries ... are incomplete`.

### Верификация

После любого типа бэкапа выполняется:

```bash
pg_verifybackup "$target_dir/data"
```

Утилита сверяет файлы в `data/` с `data/backup_manifest`. Успех
фиксируется строкой `pg_verifybackup: УСПЕШНО`.

### Очистка временных файлов конфигурации в PGDATA

Перед созданием бэкапа скрипт удаляет из `$PG_DATA_DIR` файлы, похожие на
временные копии конфигурации:

- `pg_hba.conf.*`, `pg_ident.conf.*`, `postgresql*.conf.*`
- `*.swp`, `.#*` (следы редакторов)

Это предотвращает попадание «мусорных» файлов в `pg_basebackup`, если
администратор редактировал конфиги во время работы сервера. Если каталог
`$PG_DATA_DIR` недоступен для записи — выводится предупреждение, работа
продолжается.

---

## Структура каталогов

```
$BACKUP_ROOT/                                  # /backup/pg_backup
├── .force_full                                # маркер (опционально)
├── full_20261216T1529/                        # цепочка #1 (timeline 1 — устарела)
│   ├── data/                                  # полный бэкап
│   │   ├── backup_manifest
│   │   ├── backup_label
│   │   ├── base/
│   │   ├── global/
│   │   ├── pg_wal/
│   │   └── ...
│   ├── inc_20261216T1540/                     # инкремент #1
│   │   └── data/
│   └── inc_20261216T1730/                     # инкремент #2 (пустой — упал)
│       └── data/
└── full_20261216T1752/                        # цепочка #2 (timeline 3 — активна)
    └── data/
        ├── backup_manifest
        └── ...
```

### Правила именования

| Шаблон | Что означает |
|---|---|
| `full_YYYYMMDDTHHMM` | Полный бэкап, созданный в указанное время |
| `inc_YYYYMMDDTHHMM` | Инкрементальный бэкап внутри активной цепочки |

Сортировка по имени = сортировка по времени создания (при условии, что
часовой пояс и формат не меняются).

### Восстановление

- **Из полного бэкапа**: скопировать `full_*/data/` в целевой `PGDATA` и
  запустить PostgreSQL.
- **Из цепочки full + inc**: использовать `pg_combinebackup`:

  ```bash
  pg_combinebackup \
      -o /path/to/restored \
      full_20261216T1752/data \
      full_20261216T1752/inc_20261216T1800/data
  ```

  Результирующий каталог эквивалентен полному бэкапу на момент последнего
  инкремента.

---

## Переменные и параметры

### Жёстко заданные (из шаблона)

| Переменная | Источник | Назначение |
|---|---|---|
| `BACKUP_ROOT` | `{{ pg_backup_dir }}` | Корень резервных копий |
| `CHAIN_RETENTION_DAYS` | `{{ backup_chain_retention_days }}` | **Зарезервировано**, в текущей версии не используется |
| `PGPORT` | `{{ pg_port }}` | Порт подключения |
| `PGUSER` | `{{ pg_replication_user }}` | Пользователь репликации |
| `PG_DATA_DIR` | `{{ pg_data_dir }}` | Каталог данных (для очистки) |
| `PG_BIN` | определяется динамически | Каталог утилит PostgreSQL |
| `BACKUP_TIMESTAMP` | `date +%Y%m%dT%H%M` | Метка времени для имён каталогов |
| `MARKER_FILE` | `$BACKUP_ROOT/.force_full` | Маркер принудительного full |

### Из окружения

| Переменная | Эффект |
|---|---|
| `FORCE_FULL=1` | Принудительный полный бэкап (эквивалент `--full`) |

### Аргументы командной строки

| Аргумент | Эффект |
|---|---|
| `--full`, `-f`, `--new-chain` | Принудительный полный бэкап |
| `-h`, `--help` | Вывод справки и выход с кодом 0 |
| Любой другой | Ошибка, выход с кодом 1 |

---

## Логирование и коды возврата

### Формат логов

Все сообщения имеют префикс:

```
[YYYY-MM-DD HH:MM:SS] [backup.sh] <текст>
```

Дополнительно выводятся сообщения от `pg_basebackup` и `pg_verifybackup`
(с `--progress` и `--verbose`).

### Лог начала и окончания

```
[2026-12-16 17:52:58] [backup.sh] СТАРТ выполнения backup.sh
[2026-12-16 17:53:02] [backup.sh] Итог: тип=full, каталог=/backup/pg_backup/full_20261216T1752
[2026-12-16 17:53:02] [backup.sh] ЗАВЕРШЕНИЕ выполнения backup.sh (код возврата: 0, длительность: 4 сек)
```

Блок `trap ... EXIT` гарантирует, что финальная строка будет выведена
**всегда** — при успехе, при ошибке и при прерывании сигналом.

### Коды возврата

| Код | Причина |
|---|---|
| `0` | Успех |
| `1` | Ошибка аргументов, отсутствие утилит PostgreSQL, ошибка `pg_basebackup`/`pg_verifybackup` |
| Другой | Проброс кода из `trap` (например, `130` при SIGINT) |

### Рекомендуемый способ запуска из cron

```cron
# каждые 30 минут — авто-режим (full или incremental)
*/30 * * * * postgres /postgres/scripts/backup.sh >> /postgres/scripts/backup.cron.log 2>&1
```

---

## Примеры

### 1. Плановый запуск (авто-режим)

```bash
/postgres/scripts/backup.sh
```

- При первом запуске создаст `full_<ts>`.
- При последующих — `inc_<ts>` внутри последнего `full_*` с манифестом.

### 2. Принудительный полный бэкап

```bash
/postgres/scripts/backup.sh --full
```

- Создаст `full_<ts>` независимо от наличия старой цепочки.
- Старая цепочка **сохраняется** и может быть использована для восстановления.
- Следующий плановый запуск создаст инкремент уже от **нового** full.

### 3. Отложенный полный бэкап через маркер

```bash
touch /backup/pg_backup/.force_full
# Дождаться следующего срабатывания cron
```

Удобно, когда cron-строка не должна меняться, а нужно инициировать
полный бэкап «к следующему запуску».

### 4. Полный бэкап через переменную окружения

```bash
FORCE_FULL=1 /postgres/scripts/backup.sh
```

Удобно для systemd-юнитов или Ansible-задач.

### 5. Справка

```bash
/postgres/scripts/backup.sh --help
```

---

## Диагностика и устранение проблем

### Ошибка `WAL summaries are required ... but the summaries ... are incomplete`

**Симптом:**

```
pg_basebackup: error: could not initiate base backup: ERROR:  WAL summaries are
required on timeline 1 from 0/2000110 to 0/5024048, but the summaries for that
timeline and LSN range are incomplete
```

**Причина.** Для запрошенного диапазона LSN на указанной timeline
отсутствуют файлы WAL-сводок в `pg_wal/summaries/`. Типичные сценарии:

1. `summarize_wal` был включён **после** создания базового бэкапа.
2. Файлы сводок удалены раньше срока (например, `wal_summary_keep_time`
   меньше, чем интервал между full и inc).
3. **Смена timeline** (TLI) на сервере: базовый бэкап был на TLI 1,
   а текущая — TLI 3. Сводки для старой TLI отсутствуют.

**Диагностика:**

```sql
-- Параметры
SHOW summarize_wal;
SHOW wal_summary_keep_time;
SHOW wal_level;

-- Какие сводки доступны
SELECT * FROM pg_available_wal_summaries()
ORDER BY end_lsn DESC LIMIT 10;

-- Состояние суммаризатора
SELECT * FROM pg_get_wal_summarizer_state();

-- Процесс суммаризатора
SELECT pid, state, wait_event
FROM pg_stat_activity
WHERE backend_type = 'walsummarizer';

-- Текущая timeline
SELECT pg_current_wal_lsn();
-- Сравните с LSN в ошибке
```

**Решение.** Создать новый полный бэкап на текущей timeline:

```bash
/postgres/scripts/backup.sh --full
```

Старая цепочка остаётся доступной для восстановления, но перестаёт быть
основой для новых инкрементов.

### Ошибка `утилиты PostgreSQL ... не найдены`

Скрипт не нашёл `pg_basebackup`, `pg_verifybackup` и `pg_combinebackup`
ни в `/usr/lib/postgresql/{{ pg_version }}/bin`, ни в
`/usr/pgsql-{{ pg_version }}/bin`. Проверьте установку пакета
`postgresql-{{ pg_version }}` (Debian) или `postgresql{{ pg_version }}-server`
(RHEL).

### Ошибка `неизвестный аргумент`

Скрипт не распознал аргумент. Запустите с `--help` для справки.

### Пустой каталог `inc_*/data/` после падения

Если `pg_basebackup` упал на этапе создания инкремента, он удаляет
содержимое `data/`, но оставляет сам каталог. Это безопасно (следующий
запуск создаст новый `inc_*` с другой меткой времени), но можно удалить
вручную:

```bash
find /backup/pg_backup -type d -name 'inc_*' -empty -delete
```

### Маркер `.force_full` не удаляется

Если бэкап упал — маркер остаётся, следующий запуск повторит попытку.
Это **корректное поведение**. Если нужно сбросить вручную:

```bash
rm -f /backup/pg_backup/.force_full
```

---

## Ограничения и известные особенности

### 1. `CHAIN_RETENTION_DAYS` не используется

Переменная определена, но логика удаления старых цепочек в текущей версии
скрипта **не реализована**. Устаревшие `full_*` и их `inc_*` накапливаются
и удаляются только вручную. Планируется добавить retention-логику в
следующих версиях.

### 2. Активная цепочка — только последняя

`find_active_chain` возвращает **самый свежий** `full_*` с манифестом.
Инкременты всегда создаются внутри него. Если нужно продолжить работу
со «старой» цепочкой — это невозможно без ручного вмешательства
(переименования каталогов или запуска `pg_basebackup` вручную).

### 3. Нет проверки timeline

Скрипт **не сравнивает** timeline базового бэкапа и текущую timeline
сервера. Если произошла смена TLI (promotion standby, PITR), следующий
инкремент упадёт с ошибкой `WAL summaries are required`. Оператор должен
самостоятельно запустить `--full` после смены TLI.

### 4. Маркерный файл не блокирует параллельные запуски

Скрипт не использует `flock`. Если cron запустит два экземпляра
одновременно (например, при затянувшемся бэкапе), они могут создать
конфликтующие каталоги `inc_<ts>` с одинаковой меткой времени (разрешение
метки — минуты). На практике маловероятно, но стоит иметь в виду.

### 5. `--format=plain` и `--target=client`

Все бэкапы создаются в plain-формате на клиенте. Это требуется для
`pg_combinebackup` при восстановлении из цепочки. Переход на `tar` или
`server`-target потребует пересмотра логики восстановления.

### 6. Пароль не передаётся через `--pgpassword`

Скрипт полагается на `.pgpass` или `PGPASSWORD` из `backup.ini`. Убедитесь,
что файл `.pgpass` доступен пользователю `postgres` (или тому, от кого
запускается скрипт).

---

## Приложения

### Полный список команд `pg_basebackup`

**Полный бэкап:**

```bash
pg_basebackup \
    --pgdata="$target_dir/data" \
    --format=plain \
    --target=client \
    --wal-method=stream \
    --label="$BACKUP_TIMESTAMP" \
    --port="$PGPORT" \
    --manifest-checksums="CRC32C" \
    --no-password \
    --progress \
    --verbose
```

**Инкрементальный бэкап:**

```bash
pg_basebackup \
    --pgdata="$target_dir/data" \
    --incremental="$active_chain/data/backup_manifest" \
    --format=plain \
    --target=client \
    --wal-method=stream \
    --label="$BACKUP_TIMESTAMP" \
    --port="$PGPORT" \
    --manifest-checksums="CRC32C" \
    --no-password \
    --progress \
    --verbose
```

### Полезные SQL-запросы для мониторинга

```sql
-- Проверка настройки WAL-суммаризации
SHOW summarize_wal;
SHOW wal_summary_keep_time;
SHOW wal_level;

-- Доступные сводки
SELECT * FROM pg_available_wal_summaries()
ORDER BY end_lsn DESC LIMIT 10;

-- Состояние суммаризатора
SELECT * FROM pg_get_wal_summarizer_state();

-- Процесс суммаризатора
SELECT pid, state, wait_event, backend_type
FROM pg_stat_activity
WHERE backend_type = 'walsummarizer';

-- Текущий LSN и timeline
SELECT pg_current_wal_lsn(), pg_current_wal_insert_lsn();
```

### Полезные shell-команды

```bash
# Проверить, что маркер не остался
ls -la /backup/pg_backup/.force_full 2>/dev/null \
    && echo "STALE MARKER!" || echo "OK"

# Удалить пустые inc_* от упавших инкрементов
find /backup/pg_backup -type d -name 'inc_*' -empty -delete

# Проверить наличие манифеста в последнем full
ls /backup/pg_backup/full_*/data/backup_manifest

# Просмотреть лог в реальном времени
tail -f /postgres/scripts/backup.cron.log
```
```
