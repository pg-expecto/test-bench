# PostgreSQL Base Backup Automation

Набор bash-скриптов для автоматизации базового резервного копирования кластера PostgreSQL с помощью `pg_basebackup`, с ротацией копий и логированием каждого запуска.

Скрипты рассчитаны на PostgreSQL 16–19 и проверены по документации [`pg_basebackup`](https://postgrespro.ru/docs/postgresql/19/app-pgbasebackup).

---

## Содержание

- [Стратегия резервного копирования](#стратегия-резервного-копирования)
- [Структура репозитория](#структура-репозитория)
- [Структура каталога с резервными копиями](#структура-каталога-с-резервными-копиями)
- [Требования](#требования)
- [Установка и настройка](#установка-и-настройка)
  - [1. Размещение файлов](#1-размещение-файлов)
  - [2. Настройка аутентификации без пароля](#2-настройка-аутентификации-без-пароля)
  - [3. Файл конфигурации `backup.ini`](#3-файл-конфигурации-backupini)
  - [4. Проверка запуска](#4-проверка-запуска)
- [Расписание cron](#расписание-cron)
- [Логирование](#логирование)
- [Восстановление из резервной копии](#восстановление-из-резервной-копии)
- [Устранение неполадок](#устранение-неполадок)
- [Безопасность](#безопасность)
- [Расширение и доработка](#расширение-и-доработка)

---

## Стратегия резервного копирования

| Параметр | Значение | Обоснование |
|---|---|---|
| **Тип копии** | Полная базовая (`pg_basebackup`) | Гарантированно целостный снимок кластера, поддерживается PostgreSQL «из коробки». |
| **Формат** | `tar` + `gzip` | Удобно хранить и переносить; tar-архивы можно распаковать в любой момент. |
| **Метод передачи WAL** | `stream` | Не требует отдельного архива WAL; потоковая передача через репликационное соединение. |
| **Частота** | Ежедневно в 02:00 | Ночное окно минимизирует нагрузку на рабочий кластер. |
| **Хранение** | 7 дней | Ежедневная очистка подкаталогов старше 7 дней. |
| **Расположение** | `/backup/pg_backup/<YYYYMMDDTHH24MI>/` | Каждый запуск — отдельный каталог: удобно для аудита и восстановления конкретной копии. |
| **Логирование** | `<YYYYMMDDTHH24MI>/backup.log` | Протокол конкретного запуска лежит рядом с его файлами. |
| **Аутентификация** | Без пароля (Unix-сокет + `peer` или `.pgpass`) | Автоматизация из cron не должна ждать ввода пароля. |

### Принципы

1. **Атомарность запуска.** Каждый запуск пишет в собственный подкаталог; неудачный запуск не портит предыдущие копии.
2. **Разделение ответственности.** `backup.sh` создаёт копию, `cleanup_backups.sh` удаляет устаревшие. Падение бэкапа не блокирует очистку.
3. **Явное логирование.** Каждый запуск имеет собственный лог рядом с данными; журнал очисток — отдельный.
4. **Безопасность.** Удаляются только каталоги, чьё имя строго соответствует шаблону `YYYYMMDDTHH24MI`; файлы и симлинки в корне каталога не трогаются.

---

## Структура репозитория

```
.
├── README.md                 # этот файл
├── backup.sh                 # создание базовой резервной копии
├── cleanup_backups.sh        # удаление копий старше N дней
├── backup.ini                # конфигурация для backup.sh
└── logrotate-pg-backup.conf  # опционально: ротация cleanup.log
```

---

## Структура каталога с резервными копиями

```
/backup/pg_backup/
├── 20261208T0200/
│   ├── backup.log                    # протокол запуска
│   └── data/
│       ├── base.tar.gz               # данные кластера
│       └── pg_wal.tar.gz             # WAL, сгенерированный во время копирования
├── 20261209T0200/
│   └── ...
├── 20261214T0200/
│   └── ...
└── cleanup.log                       # журнал очисток (общий)
```

**Почему данные лежат в `data/`, а не прямо в `<timestamp>/`**  
В режиме `tar` утилита `pg_basebackup` требует, чтобы каталог `--pgdata` был **пустым** на момент запуска. Если положить туда `backup.log`, утилита завершится с ошибкой `directory ... exists but is not empty`. Поэтому лог и файлы разделены.

---

## Требования

- PostgreSQL 16+ (проверено для 19).
- Bash 4.4+ (используются процесс-подстановки `>(...)`).
- `pg_basebackup` в `PATH` (для cron — см. раздел [Расписание cron](#расписание-cron)).
- Пользователь `postgres` (или другая учётная запись, от имени которой работает PostgreSQL и которая запускает скрипты).
- Учётная запись PostgreSQL должна иметь роль `SUPERUSER` или `REPLICATION` + `LOGIN` (по умолчанию `postgres` подходит).

---

## Установка и настройка

### 1. Размещение файлов

```bash
sudo -u postgres mkdir -p /postgres/scripts
sudo -u postgres cp backup.sh cleanup_backups.sh backup.ini /postgres/scripts/
sudo -u postgres chmod 0750 /postgres/scripts/backup.sh /postgres/scripts/cleanup_backups.sh
sudo -u postgres chmod 0640 /postgres/scripts/backup.ini
```

> `backup.ini` содержит логин/хост — держите права `0640` или строже.

### 2. Настройка аутентификации без пароля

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

### 3. Файл конфигурации `backup.ini`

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

| Параметр | Описание | Ключ `pg_basebackup` |
|---|---|---|
| `backup_dir` | Корневой каталог для всех резервных копий | — |
| `format` | Формат вывода (`tar` или `plain`) | `--format` |
| `write-recovery-conf` | Создавать `standby.signal` и настройки в `postgresql.auto.conf` | `--write-recovery-conf` (флаг, если `true`) |
| `target` | Куда передавать результат (`client`, `server`, `blackhole`) | `--target` |
| `wal-method` | Метод передачи WAL (`stream`, `fetch`, `none`) | `--wal-method` |
| `gzip` | Сжатие tar-архивов | `--gzip` (флаг, если `true`) |
| `label` | Метка копии. `CURRENT_DATE` → `YYYYMMDDTHH24MI` | `--label` |
| `progress` | Индикатор прогресса | `--progress` |
| `verbose` | Подробный вывод | `--verbose` |
| `host` | Хост или путь к каталогу сокета | `--host` (не передаётся при пути к сокету) |
| `port` | Порт | `--port` |

**Комментарии** в `backup.ini` — `#` или `;` в начале строки или после значения.

### 4. Проверка запуска

```bash
sudo -u postgres /postgres/scripts/backup.sh
```

Ожидаемый результат:

```
Каталог для файлов копии (--pgdata): /backup/pg_backup/20261214T1205/data
pg_basebackup --pgdata=/backup/pg_backup/20261214T1205/data --format=tar ...
```

Если появилось `Password:` — вернитесь к разделу [2](#2-настройка-аутентификации-без-пароля).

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
# Ежедневный бэкап в 02:00
0 2 * * *  /postgres/scripts/backup.sh           >> /postgres/scripts/backup.cron.log  2>&1

# Ежедневная очистка копий старше 7 дней в 03:00
0 3 * * *  /postgres/scripts/cleanup_backups.sh  >> /postgres/scripts/cleanup.cron.log 2>&1
```

**Важно:**

- `PATH` в cron минимальный. Если `pg_basebackup` не в `/usr/bin`, укажите его каталог в `PATH` или добавьте `export PATH=...` в начало `backup.sh`.
- Очистка вынесена в отдельную задачу: если бэкап упадёт, старые копии всё равно будут удалены по расписанию.
- Не запускайте обе задачи одновременно — оставьте разрыв минимум в 1 час (или проверяйте в `cleanup_backups.sh`, что `pg_basebackup` не работает, через `pgrep`).

---

## Логирование

| Файл | Что пишется | Растёт |
|---|---|---|
| `/backup/pg_backup/<timestamp>/backup.log` | Полный протокол запуска `pg_basebackup` | По файлу на запуск, удаляется вместе с каталогом |
| `/backup/pg_backup/cleanup.log` | Журнал очисток | Постоянно — см. `logrotate-pg-backup.conf` |
| `/postgres/scripts/backup.cron.log` | Только сообщения до старта логирования (например, отсутствие `backup.ini`) | Постоянно, обычно пуст |
| `/postgres/scripts/cleanup.cron.log` | Только сообщения до старта логирования | Постоянно, обычно пуст |

Опциональная ротация `cleanup.log` — `/etc/logrotate.d/pg-backup`:

```conf
/backup/pg_backup/cleanup.log {
    weekly
    rotate 4
    compress
    missingok
    notifempty
    copytruncate
}
```

---

## Восстановление из резервной копии

Предполагается, что в `backup.ini` указан `format = tar` и `gzip = true`.

1. Остановить целевой кластер PostgreSQL (или подготовить пустой `$PGDATA`).
2. Создать каталог данных и распаковать `base.tar.gz`:

   ```bash
   mkdir -p /var/lib/postgresql/19/main
   chown -R postgres:postgres /var/lib/postgresql/19/main
   tar -xzf /backup/pg_backup/20261214T1205/data/base.tar.gz \
       -C /var/lib/postgresql/19/main
   ```

3. Если нужен режим recovery — создать `standby.signal` в `$PGDATA` (или включить `restore_command` для `pg_wal.tar.gz`).
4. При необходимости восстановить WAL:

   ```bash
   mkdir -p /var/lib/postgresql/19/archive
   tar -xzf /backup/pg_backup/20261214T1205/data/pg_wal.tar.gz \
       -C /var/lib/postgresql/19/archive
   ```

5. Запустить PostgreSQL.

> Для точного восстановления на нужный момент времени используйте `recovery_target_time` и отдельный архив WAL — это выходит за рамки данного набора скриптов.

---

## Устранение неполадок

| Симптом | Причина | Решение |
|---|---|---|
| `Password:` при запуске | Не настроена аутентификация без пароля | Раздел [2](#2-настройка-аутентификации-без-пароля) |
| `directory ... exists but is not empty` | Запущена старая версия скрипта, где `--pgdata` указывал на корень `backup_dir` | Проверить `grep BACKUP_TIMESTAMP backup.sh`; заменить на актуальную версию |
| `pg_basebackup: command not found` в cron | `PATH` в cron не содержит каталог с утилитой | Прописать `PATH=...` в crontab или в `backup.sh` |
| `каталог ... уже существует и не пуст` | Повторный запуск в ту же минуту | Подождать следующей минуты или изменить формат `BACKUP_TIMESTAMP` (добавить секунды) |
| `ОШИБКА: неизвестный параметр` в логе | В `backup.ini` ключ с опечаткой | Проверить соответствие ключей таблице выше |
| Пустой `backup.cron.log`, но бэкап не создаётся | Сработала защита «повторный запуск» | Уменьшить частоту cron или использовать секунды в имени папки |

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

## Безопасность

- **Не храните пароль** в `backup.ini`. Используйте `peer` или `.pgpass` с правами `0600`.
- **Права на каталог `/backup/pg_backup`** — `0700` для пользователя `postgres`; резервная копия содержит все данные кластера.
- **Скрипты** — `0750`, `backup.ini` — `0640`.
- **`cleanup_backups.sh`** удаляет только каталоги с именем строго `YYYYMMDDTHH24MI` (дополнительная защита от удаления «чего попало» при ошибке в конфигурации).
- **`--no-password`** в `backup.sh` — страховка: если аутентификация без пароля не настроена, скрипт сразу завершится с ошибкой, а не будет висеть в ожидании ввода.
- **Репликационная роль** должна иметь только необходимые привилегии (`REPLICATION` + `LOGIN`), без `SUPERUSER`, если `pg_basebackup` этого требует в вашей версии.

---

## Расширение и доработка

Возможные направления:

- **Отправка копий в объектное хранилище** (S3/MinIO) — `target=server` + `pg_basebackup` с ключами хранилища, либо пост-обработка `rclone`/`aws s3 cp`.
- **Проверка целостности** — `pg_verifybackup` для `format=plain` или распаковка tar и проверка контрольных сумм.
- **Уведомления** — по коду завершения `pg_basebackup` отправлять сообщение в Telegram/Slack/email.
- **Инкрементальные копии** — `pg_basebackup --incremental` (PostgreSQL 17+).
- **Шифрование** — `gpg`/`age` после сжатия.
- **Мониторинг** — экспорт метрик (размер копии, длительность, статус последнего запуска) в Prometheus через `textfile_exporter`.

При доработках сохраняйте принцип: **файлы, сгенерированные в рамках одного запуска, должны лежать в одном подкаталоге и не пересекаться с другими запусками.**

---

## Лицензия

MIT. См. файл `LICENSE` в репозитории.
