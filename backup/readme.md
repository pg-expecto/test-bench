# PostgreSQL Base Backup Automation

Набор bash-скриптов для автоматизации резервного копирования кластера PostgreSQL с поддержкой **инкрементальных бэкапов (PostgreSQL 17+)**. Скрипты создают цепочки «полный + ежедневные инкременты», проверяют их целостность, удаляют устаревшие цепочки и ведут подробное логирование каждого запуска.

Проверено по документации:
- [`pg_basebackup`](https://postgrespro.ru/docs/postgresql/19/app-pgbasebackup)
- [`pg_verifybackup`](https://postgrespro.ru/docs/postgresql/19/app-pgverifybackup)
- [`pg_combinebackup`](https://postgrespro.ru/docs/postgresql/19/app-pgcombinebackup)

---

## Содержание

- [Стратегия резервного копирования](#стратегия-резервного-копирования)
- [Как устроены инкрементальные бэкапы PG17+](#как-устроены-инкрементальные-бэкапы-pg17)
- [Структура репозитория](#структура-репозитория)
- [Структура каталога с резервными копиями](#структура-каталога-с-резервными-копиями)
- [Требования](#требования)
- [Настройка PostgreSQL](#настройка-postgresql)
  - [Параметры `postgresql.conf`](#параметры-postgresqlconf)
  - [Перезапуск и проверка](#перезапуск-и-проверка)
  - [Аутентификация без пароля](#аутентификация-без-пароля)
- [Установка скриптов](#установка-скриптов)
  - [Файл конфигурации `backup.ini`](#файл-конфигурации-backupini)
  - [Проверка запуска](#проверка-запуска)
- [Расписание cron](#расписание-cron)
- [Логирование](#логирование)
- [Восстановление из цепочки](#восстановление-из-цепочки)
  - [Восстановление без PITR](#восстановление-без-pitr)
  - [PITR на момент времени](#pitr-на-момент-времени)
- [Устранение неполадок](#устранение-неполадок)
- [Безопасность](#безопасность)
- [Расширение и доработка](#расширение-и-доработка)
- [Лицензия](#лицензия)

---

## Стратегия резервного копирования

| Параметр | Значение | Обоснование |
|---|---|---|
| **Тип копии** | `pg_basebackup` — полная + инкременты (PG17+) | Целостность «из коробки», минимальный объём ежедневных копий. |
| **Формат** | `plain` (каталог) | Требование `pg_combinebackup` в PG17: только plain-каталоги. |
| **Метод передачи WAL** | `stream` | Не требует отдельного архива WAL; потоковая передача. |
| **Частота** | Ежедневно в 02:00 | Ночное окно минимизирует нагрузку. |
| **Политика** | 1 полный + ежедневные инкременты в течение 7 дней, затем новая цепочка | Баланс между объёмом хранения и временем восстановления. |
| **Хранение** | `chain-retention-days = 7` | Определяется по дате **начала** цепочки (полного бэкапа). |
| **Расположение** | `/backup/pg_backup/full_<TS>/` + `inc_<TS>/` | Явный признак типа копии в имени; цепочка — единое целое. |
| **Логирование** | `<backup>/backup.log` | Протокол конкретного запуска лежит рядом с его файлами. |
| **Верификация** | `pg_verifybackup` после каждого запуска | Немедленное обнаружение битых копий. |
| **Тест восстановления** | `verify_chain.sh` раз в неделю | Единственный способ убедиться, что цепочка действительно восстанавливается. |
| **Аутентификация** | Unix-сокет + `peer` или `.pgpass` | Cron не должен ждать ввода пароля. |

### Принципы

1. **Цепочка — единое целое.** Инкремент бесполезен без полного бэкапа-предка. Хранить и удалять нужно цепочку, а не отдельные папки.
2. **Атомарность запуска.** Каждый запуск пишет в собственный подкаталог; неудачный запуск не портит предыдущие копии.
3. **Разделение ответственности.** `backup.sh` создаёт копию и решает, полный или инкремент. `cleanup_backups.sh` удаляет цепочки старше N дней. `verify_chain.sh` проверяет восстановимость.
4. **Явное логирование.** Каждый запуск имеет собственный лог рядом с данными; журналы очисток и проверок — отдельные.
5. **Безопасность.** Удаляются только каталоги с именем строго `full_YYYYMMDDTHH24MI`; файлы и симлинки в корне каталога не трогаются.

---

## Как устроены инкрементальные бэкапы PG17+

Начиная с PostgreSQL 17 в ядре появился полноценный механизм инкрементальных бэкапов:

1. **WAL summarizer** — фоновый процесс читает WAL и пишет компактные сводки в `$PGDATA/pg_wal/summaries/` (какие блоки каких файлов менялись в каком диапазоне LSN).
2. **Полный бэкап** создаёт `backup_manifest` с указанием WAL-диапазона.
3. **Инкрементальный бэкап** через `pg_basebackup --incremental=<манифест предка>` передаёт только изменившиеся блоки.
4. **Восстановление** — только через `pg_combinebackup`: склеивает полный бэкап + все инкременты по цепочке в один каталог кластера.
5. **Проверка** — `pg_verifybackup` с опцией `-i <манифест предка>` для инкрементов.

**Ключевое следствие:** нельзя удалить предка, пока существуют его потомки. Ретеншен должен работать на уровне цепочки целиком.

### Схема цепочки

```
full_20261214T0201 ──► inc_20261215T0201 ──► inc_20261216T0201 ──► … ──► inc_20261220T0201
(день 0)                (день 1)              (день 2)                    (день 6)

На 8-й день full_20261214T0201 считается устаревшим (7 дней),
создаётся новый full_20261221T0201 — новая цепочка.
Старую цепочку удалит cleanup_backups.sh.
```

---

## Структура репозитория

```
.
├── README.md                 # этот файл
├── backup.sh                 # создание полного или инкрементального бэкапа
├── cleanup_backups.sh        # удаление цепочек старше N дней
├── verify_chain.sh           # тестовая склейка + верификация последней цепочки
├── backup.ini                # конфигурация для backup.sh
└── logrotate-pg-backup.conf  # опционально: ротация cleanup.log и verify_chain.log
```

---

## Структура каталога с резервными копиями

```
/backup/pg_backup/
├── full_20261214T0201/                     # ← начало цепочки (полный бэкап)
│   ├── backup.log                          # протокол запуска
│   └── data/                               # --pgdata для pg_basebackup
│       ├── backup_manifest                 # манифест (обязателен для цепочки)
│       ├── PG_VERSION
│       ├── base/
│       ├── global/
│       └── …                               # остальные файлы кластера
├── full_20261214T0201/inc_20261215T0201/  # ← инкремент внутри цепочки
│   ├── backup.log
│   └── data/
│       ├── backup_manifest                 # манифест инкремента
│       └── …                               # только изменившиеся блоки
├── full_20261214T0201/inc_20261216T0201/
│   └── …
├── full_20261221T0201/                     # ← новая цепочка (после истечения старой)
│   └── …
├── cleanup.log                             # журнал очисток
└── verify_chain.log                        # журнал тестовых восстановлений
```

**Почему `data/` отделён от `backup.log`**  
`pg_basebackup` требует, чтобы `--pgdata` указывал на **пустой** каталог. Лог и файлы разделены: лог лежит в корне `<full_*|inc_*>`, а `--pgdata` указывает на `data/`.

**Почему инкременты лежат внутри `full_*`, а не рядом**  
Цепочка — единое целое. Удаление `full_20261214T0201` через `rm -rf` автоматически уносит все вложенные `inc_*` — нельзя случайно оставить «сиротские» инкременты.

---

## Требования

- **PostgreSQL 17+** (проверено для 19). Инкременты появились в PG17.
- Bash 4.4+ (используются процесс-подстановки `>(...)`).
- **Утилиты PostgreSQL в `PATH`** или в стандартных каталогах (`/usr/lib/postgresql/<ver>/bin`, `/usr/pgsql-<ver>/bin`):
  - `pg_basebackup`
  - `pg_verifybackup`
  - `pg_combinebackup` (для `verify_chain.sh`)
- Пользователь `postgres` (или учётная запись, от имени которой работает PostgreSQL).
- Роль PostgreSQL с привилегиями `REPLICATION` + `LOGIN` (или `SUPERUSER`, как `postgres` по умолчанию).
- Свободное место для хранения цепочки: `full + 7 × inc`. При типичной нагрузке это ~2–3 размера кластера.

---

## Настройка PostgreSQL

### Параметры `postgresql.conf`

Откройте `$PGDATA/postgresql.conf` и установите:

```conf
# --- Обязательное для инкрементальных бэкапов PG17+ ---
wal_level = replica
summarize_wal = on
wal_summary_keep_time = '10d'          # должно быть > chain-retention-days (7)

# --- Рекомендуется для PITR ---
archive_mode = on
archive_command = 'test ! -f /archive/pg_wal/%f && cp %p /archive/pg_wal/%f'

# --- Косвенно влияет на объём сводок; подберите под нагрузку ---
max_wal_size = 2GB
```

| Параметр | Контекст | Применение |
|---|---|---|
| `wal_level` | `postmaster` | требуется **перезапуск** |
| `summarize_wal` | `postmaster` | требуется **перезапуск** |
| `wal_summary_keep_time` | `sighup` | достаточно `reload` |
| `archive_mode` | `postmaster` | требуется **перезапуск** |
| `archive_command` | `sighup` | достаточно `reload` |
| `max_wal_size` | `sighup` | достаточно `reload` |

> **Важно:** `wal_summary_keep_time` должен быть **больше** `chain-retention-days`. Иначе к моменту создания инкремента сводки за нужный диапазон уже будут удалены, и `pg_basebackup --incremental` завершится ошибкой `could not find WAL summary file`. Для 7-дневной цепочки значение по умолчанию `10d` — минимально допустимое; лучше `14d` или `21d`.

Создайте каталог архива WAL, если включили `archive_mode`:

```bash
sudo -u postgres mkdir -p /archive/pg_wal
sudo -u postgres chmod 0700 /archive/pg_wal
```

### Перезапуск и проверка

```bash
# Резервная копия конфигурации перед правкой
sudo -u postgres cp "$PGDATA/postgresql.conf" "$PGDATA/postgresql.conf.bak.$(date +%Y%m%d)"

# Перезапуск (параметры уровня postmaster)
sudo systemctl restart postgresql
# или: sudo -u postgres pg_ctl -D "$PGDATA" restart -m fast

# Проверка, что сервер поднялся
sudo -u postgres pg_isready
```

Проверьте параметры через SQL:

```sql
SHOW wal_level;               -- ожидается: replica или logical
SHOW summarize_wal;           -- ожидается: on
SHOW wal_summary_keep_time;   -- ожидается: >= 10d
SHOW archive_mode;            -- ожидается: on (если включали)
```

Проверьте, что суммаризатор работает:

```sql
-- Список доступных сводок: (tli, start_lsn, end_lsn)
SELECT * FROM pg_available_wal_summaries();
```

> **Первые минуты после перезапуска** запрос может вернуть **пустой результат** — это нормально: суммаризатор ещё не успел сгенерировать сводки. Подождите 5–15 минут под нагрузкой или сгенерируйте WAL вручную (например, `SELECT pg_switch_wal();`).

Проверка на файловой системе:

```bash
sudo -u postgres ls -la "$PGDATA/pg_wal/summaries/" | tail
# Должны появиться файлы вида: 000000010000000000000001.summary
```

> **Не удаляйте содержимое `pg_wal/summaries/` вручную** — это сломает цепочку. Чистит его сам PostgreSQL по `wal_summary_keep_time`.

> **Смена мажорной версии PostgreSQL** (`pg_upgrade`) требует начать новую цепочку — старые `full_*` несовместимы с новым кластером.

### Аутентификация без пароля

Скрипты рассчитаны на запуск из cron без интерактивного ввода пароля. Возможны два подхода.

#### Вариант A (рекомендуется): Unix-сокет + `peer`

**`pg_hba.conf`** (обычно `/etc/postgresql/19/main/pg_hba.conf` или `/var/lib/pgsql/19/data/pg_hba.conf`):

```
# TYPE   DATABASE        USER            ADDRESS                 METHOD
local    replication     postgres                                peer
```

Применить:

```bash
sudo -u postgres psql -c "SELECT pg_reload_conf();"
```

**`backup.ini`**:

```ini
host = /var/run/postgresql
```

Точный путь сокета можно узнать из `SHOW unix_socket_directories;`.

#### Вариант B: файл `.pgpass`

```bash
echo "localhost:5432:replication:postgres:ВАШ_ПАРОЛЬ" > ~/.pgpass
chmod 0600 ~/.pgpass
```

`host = localhost` в `backup.ini` оставить как есть.

> `pg_hba.conf` при этом должен разрешать `md5` или `scram-sha-256` для `replication` с `localhost`.

---

## Установка скриптов

```bash
sudo -u postgres mkdir -p /postgres/scripts
sudo -u postgres cp backup.sh cleanup_backups.sh verify_chain.sh backup.ini /postgres/scripts/
sudo -u postgres chmod 0750 /postgres/scripts/backup.sh \
                            /postgres/scripts/cleanup_backups.sh \
                            /postgres/scripts/verify_chain.sh
sudo -u postgres chmod 0640 /postgres/scripts/backup.ini
```

> `backup.ini` содержит логин/хост — держите права `0640` или строже.

### Файл конфигурации `backup.ini`

```ini
# --- Основные параметры ---
backup_dir = /backup/pg_backup

# ВАЖНО: для инкрементальных цепочек PG17 требуется format = plain.
# tar/gzip для частей цепочки не поддерживаются pg_combinebackup.
format = plain
gzip = false

write-recovery-conf = false
target = client
wal-method = stream

label = CURRENT_DATE
progress = true
verbose = true

host = localhost
port = 5432

# --- Параметры цепочки инкрементальных бэкапов ---
# Сколько дней живёт одна цепочка (full + все inc).
# По истечении — создаётся новый full_<timestamp>.
chain-retention-days = 7

# Контрольные суммы манифеста (обязательно для цепочки).
# Значение по умолчанию в pg_basebackup — CRC32C.
manifest-checksums = CRC32C
```

| Параметр | Описание | Ключ `pg_basebackup` |
|---|---|---|
| `backup_dir` | Корневой каталог для всех резервных копий | — |
| `format` | Формат вывода. **Только `plain`** для цепочек PG17 | `--format` |
| `write-recovery-conf` | Создавать `standby.signal` и настройки в `postgresql.auto.conf` | `--write-recovery-conf` (флаг) |
| `target` | Куда передавать результат (`client`, `server`, `blackhole`) | `--target` |
| `wal-method` | Метод передачи WAL (`stream`, `fetch`, `none`) | `--wal-method` |
| `gzip` | Сжатие (игнорируется в `plain`) | `--gzip` |
| `label` | Метка копии. `CURRENT_DATE` → `YYYYMMDDTHH24MI` | `--label` |
| `progress` | Индикатор прогресса | `--progress` |
| `verbose` | Подробный вывод | `--verbose` |
| `host` | Хост или путь к каталогу сокета | `--host` |
| `port` | Порт | `--port` |
| `chain-retention-days` | Срок жизни цепочки (дней). По умолчанию 7 | — |
| `manifest-checksums` | Алгоритм контрольных сумм манифеста. `CRC32C` по умолчанию | `--manifest-checksums` |

**Комментарии** в `backup.ini` — `#` или `;` в начале строки или после значения.

### Проверка запуска

```bash
sudo -u postgres /postgres/scripts/backup.sh
```

**Первый запуск** (цепочки ещё нет) — создаст полный бэкап:

```
Активная цепочка не найдена — будет создан полный бэкап.
Тип бэкапа:              full
Результирующий каталог:  /backup/pg_backup/full_20261214T1512
Выполняется команда:
pg_basebackup --pgdata=/backup/pg_backup/full_20261214T1512/data \
              --format=plain --target=client --wal-method=stream \
              --label=20261214T1512 --port=5432 \
              --manifest-checksums=CRC32C --no-password --progress --verbose
...
pg_verifybackup: УСПЕШНО
```

**Второй запуск** (через минуту) — создаст инкремент в этой цепочке:

```
Тип бэкапа:              incremental
Цепочка:                 /backup/pg_backup/full_20261214T1512
Результирующий каталог:  /backup/pg_backup/full_20261214T1512/inc_20261214T15XX
Манифест-предок:         /backup/pg_backup/full_20261214T1512/data/backup_manifest
Выполняется команда:
pg_basebackup --pgdata=/backup/pg_backup/full_20261214T1512/inc_20261214T15XX/data \
              ... --incremental=/backup/pg_backup/full_20261214T1512/data/backup_manifest
...
pg_verifybackup: УСПЕШНО
```

Если появилось `Password:` — вернитесь к разделу [Аутентификация без пароля](#аутентификация-без-пароля).

---

## Расписание cron

Редактировать под пользователем `postgres`:

```bash
sudo -u postgres crontab -e
```

```cron
# --- Окружение ----------------------------------------------------------
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
# Если PostgreSQL установлен из PGDG:
# PATH=/usr/pgsql-19/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

MAILTO=""

# --- Задачи -------------------------------------------------------------
# Ежедневный бэкап в 02:00 (full или inc — скрипт решает сам)
0 2 * * *  /postgres/scripts/backup.sh           >> /postgres/scripts/backup.cron.log  2>&1

# Ежедневная очистка цепочек старше 7 дней в 03:00
0 3 * * *  /postgres/scripts/cleanup_backups.sh  >> /postgres/scripts/cleanup.cron.log 2>&1

# Еженедельная проверка восстановимости в воскресенье в 04:00
0 4 * * 0  /postgres/scripts/verify_chain.sh     >> /postgres/scripts/verify_chain.cron.log 2>&1
```

**Важно:**

- `PATH` в cron минимальный. Если `pg_basebackup`, `pg_verifybackup` или `pg_combinebackup` не в `/usr/bin`, укажите их каталог в `PATH` — либо полагайтесь на автопоиск, встроенный в скрипты (см. `backup.sh`, блок `for pgbin in /usr/lib/postgresql/*/bin /usr/pgsql-*/bin`).
- `backup.sh` сам решает, делать полный или инкремент: если активная цепочка моложе `chain-retention-days`, создаётся инкремент; иначе — новый полный.
- `cleanup_backups.sh` работает на уровне цепочек: удаляет `full_*` старше `chain-retention-days` вместе со всеми вложенными `inc_*`. Отдельная задача для очистки — страховка: если бэкап упадёт, старые копии всё равно будут удалены.
- **Разносите запуски по времени** (бэкап в 02:00, очистка в 03:00, проверка в 04:00): скрипты не должны пересекаться. Если бэкап может идти дольше часа, увеличьте разрыв.
- **Не запускайте `cleanup_backups.sh` одновременно с `backup.sh`** — очистка может удалить цепочку, в которую вот-вот добавится новый инкремент. Дополнительная защита — проверка `pgrep -x pg_basebackup` в `cleanup_backups.sh`.

### Имитация cron для отладки

```bash
sudo -u postgres env -i \
    HOME=/var/lib/postgresql \
    SHELL=/bin/bash \
    PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /postgres/scripts/backup.sh
```

Если так работает, а из cron — нет, проблема почти всегда в `PATH`.

---

## Логирование

| Файл | Что пишется | Растёт |
|---|---|---|
| `<full_*\|inc_*>/backup.log` | Полный протокол запуска `pg_basebackup` и `pg_verifybackup` | По файлу на запуск; удаляется вместе с цепочкой |
| `/backup/pg_backup/cleanup.log` | Журнал очисток | Постоянно — см. `logrotate-pg-backup.conf` |
| `/backup/pg_backup/verify_chain.log` | Журнал тестовых восстановлений | Постоянно — см. `logrotate-pg-backup.conf` |
| `/postgres/scripts/backup.cron.log` | Только сообщения до старта логирования (например, отсутствие `backup.ini`) | Постоянно, обычно пуст |
| `/postgres/scripts/cleanup.cron.log` | Только сообщения до старта логирования | Постоянно, обычно пуст |
| `/postgres/scripts/verify_chain.cron.log` | Только сообщения до старта логирования | Постоянно, обычно пуст |

Опциональная ротация — `/etc/logrotate.d/pg-backup`:

```conf
/backup/pg_backup/cleanup.log
/backup/pg_backup/verify_chain.log {
    weekly
    rotate 4
    compress
    missingok
    notifempty
    copytruncate
}
```

---

## Восстановление из цепочки

Восстановление состоит из двух шагов: **склейка** (`pg_combinebackup`) и **запуск** (обычный или с PITR).

### Восстановление без PITR

Восстановление на момент завершения последнего бэкапа в цепочке:

```bash
# 1. Выбираем цепочку
CHAIN="/backup/pg_backup/full_20261214T0201"
RESTORE_DIR="/var/lib/postgresql/19/restored"

# 2. Формируем список аргументов: сначала full, потом все inc по порядку
BACKUPS=("${CHAIN}/data")
while IFS= read -r inc; do
    BACKUPS+=("${inc}/data")
done < <(find "$CHAIN" -maxdepth 1 -type d -name 'inc_*' | sort)

# 3. Склеиваем
sudo -u postgres pg_combinebackup -o "$RESTORE_DIR" --no-sync "${BACKUPS[@]}"

# 4. Права
sudo chown -R postgres:postgres "$RESTORE_DIR"

# 5. Запуск (создаём recovery.signal — нужно для PG17 при восстановлении из бэкапа)
sudo -u postgres touch "$RESTORE_DIR/recovery.signal"
sudo -u postgres pg_ctl -D "$RESTORE_DIR" -l "$RESTORE_DIR/server.log" start
```

> **Порядок аргументов `pg_combinebackup` — строго от старейшего к новейшему.** `find … | sort` сортирует `inc_YYYYMMDDTHH24MI` лексикографически, что совпадает с хронологическим порядком.

> **Флаг `--no-sync`** ускоряет склейку, но не гарантирует синхронизацию данных на диск. Если это критично, уберите его или выполните `sync` после склейки. Для тестового восстановления можно оставить.

### PITR на момент времени

Если в `backup.ini` настроен `archive_mode` и архив WAL пополняется, можно восстановиться на конкретный момент:

```bash
# 1. Склеиваем цепочку (как в предыдущем разделе)
sudo -u postgres pg_combinebackup -o "$RESTORE_DIR" --no-sync "${BACKUPS[@]}"
sudo chown -R postgres:postgres "$RESTORE_DIR"

# 2. Настраиваем PITR
sudo -u postgres touch "$RESTORE_DIR/recovery.signal"
cat <<'EOF' | sudo -u postgres tee -a "$RESTORE_DIR/postgresql.auto.conf"
restore_command = 'cp /archive/pg_wal/%f %p'
recovery_target_time = '2026-12-14 18:30:00+03'
recovery_target_action = 'promote'
EOF

# 3. Запуск
sudo -u postgres pg_ctl -D "$RESTORE_DIR" -l "$RESTORE_DIR/server.log" start
```

> **Инкрементальные бэкапы не заменяют архив WAL.** Они лишь сокращают объём копируемых файлов. Для PITR между бэкапами и после последнего бэкапа нужен `archive_command` и сохранённый WAL.

### Проверка целостности перед восстановлением

Перед склейкой можно проверить каждую часть цепочки отдельно:

```bash
# Полный бэкап
sudo -u postgres pg_verifybackup "${CHAIN}/data"

# Инкременты: каждый проверяется с указанием манифестов предков
for inc in $(find "$CHAIN" -maxdepth 1 -type d -name 'inc_*' | sort); do
    # Собираем -i для всех предков (full + более ранние inc)
    VERIFY_ARGS=(-i "${CHAIN}/data/backup_manifest")
    for prev in $(find "$CHAIN" -maxdepth 1 -type d -name 'inc_*' | sort); do
        [[ "$prev" == "$inc" ]] && break
        VERIFY_ARGS+=(-i "${prev}/data/backup_manifest")
    done
    sudo -u postgres pg_verifybackup "${VERIFY_ARGS[@]}" "${inc}/data"
done
```

Скрипт `verify_chain.sh` автоматизирует это для последней цепочки и дополнительно выполняет тестовую склейку.

---

## Устранение неполадок

| Симптом | Причина | Решение |
|---|---|---|
| `Password:` при запуске | Не настроена аутентификация без пароля | Раздел [Аутентификация без пароля](#аутентификация-без-пароля) |
| `pg_verifybackup: command not found` | Утилиты PostgreSQL в каталоге, отсутствующем в `PATH` (часто `/usr/lib/postgresql/19/bin`) | Добавить автопоиск `PATH` в `backup.sh` (см. блок `for pgbin in …`) или прописать `PATH=...` в crontab |
| `directory ... exists but is not empty` | `--pgdata` указывает на непустой каталог (старая версия скрипта или ручной запуск) | Убедиться, что используется актуальный скрипт с подкаталогом `data/`; проверить `grep PGBASEBACKUP_TARGET backup.sh` |
| `pg_basebackup: command not found` в cron | `PATH` в cron не содержит каталог с утилитой | Автопоиск `PATH` в скрипте или `PATH=...` в crontab |
| `could not find WAL summary file` | Сводки WAL за нужный диапазон уже удалены (`wal_summary_keep_time` меньше срока цепочки) | Увеличить `wal_summary_keep_time` (≥ 2× `chain-retention-days`), создать новый полный бэкап |
| `каталог ... уже существует и не пуст` | Повторный запуск в ту же минуту | Подождать следующей минуты или изменить формат `BACKUP_TIMESTAMP` (добавить секунды) |
| `ОШИБКА: неизвестный параметр` в логе | В `backup.ini` ключ с опечаткой | Проверить соответствие ключей таблице |
| `ОШИБКА: для инкрементальных бэкапов PG17+ требуется format = plain` | В `backup.ini` установлен `format = tar` | Установить `format = plain`, `gzip = false` |
| Инкремент размером с полный бэкап | Массовые изменения в кластере (VACUUM FULL, переиндексация, bulk load) | Не ошибка; планировать окна для тяжёлых операций отдельно от бэкапов |
| Пустой `backup.cron.log`, но бэкап не создаётся | Сработала защита «повторный запуск» или ошибка до старта логирования | Проверить `backup.cron.log`; уменьшить частоту cron |
| `pg_verifybackup` вернул ошибку на инкременте | Битый манифест, отсутствует предок, несовпадение system identifier | Проверить целостность цепочки; при необходимости начать новую |
| `pg_combinebackup: incompatible backups` | Разные мажорные версии, разные system identifier | Все части цепочки должны быть от одного кластера; после `pg_upgrade` — новая цепочка |

### Диагностика пропавшего `pg_verifybackup`

```bash
# Где лежит утилита
find /usr /opt -name 'pg_verifybackup' 2>/dev/null

# Ожидаемые пути:
ls -1 /usr/lib/postgresql/*/bin/pg_verifybackup      # Debian/Ubuntu (PGDG)
ls -1 /usr/pgsql-*/bin/pg_verifybackup               # RHEL/CentOS (PGDG)
```

Если утилиты нет вообще — установлен только клиентский пакет:

```bash
# Debian/Ubuntu
sudo apt install postgresql-19

# RHEL/CentOS (PGDG)
sudo dnf install postgresql19-server
```

### Диагностика суммаризатора WAL

```sql
-- Работает ли суммаризация
SHOW summarize_wal;

-- Доступные сводки
SELECT * FROM pg_available_wal_summaries();

-- Состав сводки (аргументы — диапазон LSN)
SELECT * FROM pg_wal_summary_contents('0/0'::pg_lsn, '0/0'::pg_lsn);
```

```bash
# Файлы сводок
ls -l "$PGDATA/pg_wal/summaries/" | tail

# Процесс суммаризатора (на разных сборках называется по-разному)
ps -ef | grep -i "wal summar"
```

---

## Безопасность

- **Не храните пароль** в `backup.ini`. Используйте `peer` или `.pgpass` с правами `0600`.
- **Права на каталог `/backup/pg_backup`** — `0700` для пользователя `postgres`; резервная копия содержит все данные кластера.
- **Скрипты** — `0750`, `backup.ini` — `0640`.
- **`cleanup_backups.sh`** удаляет только каталоги с именем строго `full_YYYYMMDDTHH24MI` (дополнительная защита от удаления «чего попало»).
- **`--no-password`** в `backup.sh` — страховка: если аутентификация без пароля не настроена, скрипт сразу завершится с ошибкой, а не будет висеть в ожидании ввода.
- **Репликационная роль** должна иметь только необходимые привилегии (`REPLICATION` + `LOGIN`), без `SUPERUSER`, если `pg_basebackup` этого требует в вашей версии.
- **Обязательный манифест.** Не используйте `--no-manifest` — без него цепочка не строится, а бэкап теряет часть самопроверки.
- **Не удаляйте `pg_wal/summaries/` вручную.** Чистится автоматически по `wal_summary_keep_time`.

---

## Расширение и доработка

Возможные направления:

- **Отправка цепочек в объектное хранилище** (S3/MinIO) — `rclone`/`aws s3 sync` после `pg_combinebackup`, либо `pg_basebackup --target=server`.
- **Шифрование** — `gpg`/`age` после склейки в полный каталог (не для частей цепочки — `pg_combinebackup` в PG17 читает только plain).
- **Уведомления** — по коду завершения `pg_basebackup`/`pg_verifybackup` отправлять сообщение в Telegram/Slack/email.
- **Мониторинг** — экспорт метрик (размер последнего инкремента, длительность, статус, возраст цепочки) в Prometheus через `textfile_exporter`.
- **Параллельное копирование** (`pg_basebackup --max-rate`, `--compress` в PG18+) — учитывать, что для цепочек PG17 сжатие недопустимо.
- **Дедупликация и ретеншен** — при росте объёмов имеет смысл перейти на `pgBackRest`/`Barman`/`WAL-G` (см. `inc.txt`, раздел 8).
- **Проверка восстановлением** — расширить `verify_chain.sh` до полноценного запуска склеенного кластера на тестовом порту с проверкой `pg_isready` и базового `SELECT 1`.

При доработках сохраняйте принципы:
- **Файлы одного запуска — в одном подкаталоге**, не пересекаются с другими запусками.
- **Цепочка — единое целое**: удаление и ротация только на уровне `full_*`.
- **Plain-формат для частей цепочки**: сжатие/архивирование — только после склейки.

---

## Лицензия

MIT. См. файл `LICENSE` в репозитории.
