# test_install — автоматическая установка PostgreSQL 17

Комплект автоматизации для установки и настройки PostgreSQL 17 на тестовом
стенде через AWX/Ansible. В качестве источника пакетов используется репозиторий
PGDG (`apt.postgresql.org`), роль идемпотентна и пригодна для повторных запусков.

Playbook разворачивает PostgreSQL с **нестандартной конфигурацией путей**:

- каталог данных и конфигурации — `pg_data_dir` (`/data/pg_data`)
- WAL — `pg_wal_dir` (`/wal/pg_wal`, симлинк из `pg_data_dir`)
- логи — `pg_log_dir` (`/log/pg_log`, через `logging_collector`)
- бэкапы — `pg_backup_dir` (`/backup/pg_backup`)
- запуск — через собственный systemd-unit `postgresql-custom.service`
  с `pg_ctl start -D {{ pg_data_dir }}` и `Type=forking`
- расширения — `pg_stat_statements`, `pg_wait_sampling`

## Содержание

- [Архитектура стенда](#архитектура-стенда)
- [Структура каталога](#структура-каталога)
- [Последовательность работы плейбука](#последовательность-работы-плейбука)
- [Переменные роли](#переменные-роли)
- [Требования](#требования)
- [Запуск](#запуск)
- [Верификация после установки](#верификация-после-установки)
- [Контрольный отчёт](#контрольный-отчёт)
- [Известные особенности](#известные-особенности)

## Архитектура стенда

| Узел          | Роль                                        |
|---------------|---------------------------------------------|
| `management2` | Контроллер: AWX, проект `test-bench`        |
| `psql1`       | Целевой хост: PostgreSQL 17, кластер main   |
| `psql2`       | Целевой хост: PostgreSQL 17, кластер main   |

Запуск задания: AWX job template `install-postgresql-github`, плейбук
`playbook_postgresql_install.yml`.

## Структура каталога

```
test1/test_install/
├── playbook_postgresql_install.yml   # точка входа: play для hosts psql*
├── inventory/                        # инвентарь стенда (psql1, psql2)
├── README.md                         # этот файл
└── roles/
    └── postgresql/
        ├── defaults/
        │   └── main.yml              # все переменные роли
        ├── handlers/
        │   └── main.yml              # apt update, daemon-reload, restart postgresql
        ├── tasks/
        │   ├── main.yml              # диспетчер: install → dirs → configure → tune → report
        │   ├── install.yml           # PGDG-репозиторий, ключ, пакеты, createcluster.conf
        │   ├── dirs.yml              # пользователь postgres, родительские и рабочие каталоги
        │   ├── configure.yml         # создание кластера, перенос конфигов,
        │   │                         #   postgresql.conf, маскирование сервисов, systemd-unit
        │   ├── tune.yml              # tune_after_install.sh, рестарт, ping, расширения
        │   └── report.yml            # контрольный отчёт после установки
        ├── templates/
        │   └── tune_after_install.sh.j2
        └── meta/main.yml
```

Коллекции Ansible описываются в **корне репозитория** (`collections/requirements.yml`):
AWX ищет его только там при обновлении проекта.

```yaml
---
collections:
  - name: community.postgresql
```

## Последовательность работы плейбука

### 1. `install.yml`

- Установка вспомогательных пакетов: `curl`, `ca-certificates`, `gpg`, `gnupg`
- Скачивание ключа PGDG в `/usr/share/postgresql-common/pgdg/apt.postgresql.org.asc`
- Подключение репозитория PGDG (`/etc/apt/sources.list.d/pgdg.sources`)
- **Запрет автосоздания кластера** при установке пакета:
  - создаётся каталог `/etc/postgresql-common`
  - правится `/etc/postgresql-common/createcluster.conf` →
    `create_main_cluster = false`
  - при `apt install` передаётся `dpkg_options: force-confdef,force-confold`,
    чтобы dpkg не перезаписал файл
- Установка `postgresql-17`, `postgresql-client-17`, `python3-psycopg2`,
  `postgresql-contrib-17`, `postgresql-17-pg-wait-sampling`, `zip`, `sysstat`, `procps`
- Контрольная проверка (`grep`), что `create_main_cluster = false` сохранился
  после установки пакетов

### 2. `dirs.yml`

- Создание системного пользователя `postgres` (если отсутствует)
- Создание родительских каталогов (`/data`, `/wal`, `/log`, `/backup`) с правами `root:root 0755`
- Создание рабочих каталогов PostgreSQL с владельцем `postgres:postgres`:

  | Переменная          | Значение по умолчанию | Права |
  |---------------------|-----------------------|-------|
  | `pg_data_dir`       | `/data/pg_data`       | 0700  |
  | `pg_wal_dir`        | `/wal/pg_wal`         | 0700  |
  | `pg_log_dir`        | `/log/pg_log`         | 0750  |
  | `pg_backup_dir`     | `/backup/pg_backup`   | 0750  |

  > Примечание: в тестовом стенде `/data`, `/wal`, `/log`, `/backup` — обычные
  > каталоги на корневой ФС, а не отдельные точки монтирования. Проверки
  > `pg_mount_points`/`pg_min_free_bytes` из роли удалены; при переходе на
  > выделенные ФС их стоит вернуть (assert по `ansible_mounts` и `size_available`).

### 3. `configure.yml`

- Проверка `PG_VERSION` и `postgresql.conf` в `pg_data_dir`
- Маскирование дефолтных сервисов: `postgresql@.service` и `postgresql.service`
  (`systemctl masked: true`)
- Очистка устаревшего состояния (только если `PG_VERSION` отсутствует):
  - `pg_lsclusters -h` → если найден кластер `{{ pg_version }}/main`, вызывается
    `pg_dropcluster --stop {{ pg_version }} main`
  - удаляется `/etc/postgresql/{{ pg_version }}/main` (страховка)
  - удаляется устаревший `postgresql.conf` в `pg_data_dir`
- Создание кластера:
  `pg_createcluster {{ pg_version }} main --user {{ pg_service_user }}
   --datadir {{ pg_data_dir }} -- --waldir={{ pg_wal_dir }}`
- Перенос конфигурации из `/etc/postgresql/{{ pg_version }}/main/` в `pg_data_dir`
  (bash-скрипт с `shopt -s nullglob` и `for`-циклом; без `${#...}`, чтобы
  не конфликтовать с Jinja2)
- Проверка консистентности: если `PG_VERSION` есть, а `postgresql.conf` нет —
  `fail` с пояснением (защита от разрушения данных)
- Настройка параметров `postgresql.conf` через `lineinfile` по всем ключам
  из `pg_base_conf_params` и `pg_conf_params`, включая `hba_file` и `ident_file`
- Проверка прав на `pg_log_dir` (`file` + `test -w` от пользователя `postgres`)
- Создание systemd-unit `postgresql-custom.service`:
  ```ini
  [Unit]
  Description=PostgreSQL custom cluster (data dir {{ pg_data_dir }})
  After=network-online.target
  Wants=network-online.target

  [Service]
  Type=forking
  User={{ pg_service_user }}
  Group={{ pg_service_group }}
  ExecStart=/usr/lib/postgresql/{{ pg_version }}/bin/pg_ctl -D {{ pg_data_dir }} -l {{ pg_log_dir }}/postgresql.log start
  ExecStop=/usr/lib/postgresql/{{ pg_version }}/bin/pg_ctl -D {{ pg_data_dir }} stop -m fast -w
  ExecReload=/usr/lib/postgresql/{{ pg_version }}/bin/pg_ctl -D {{ pg_data_dir }} reload
  Restart=on-failure
  RestartSec=5
  TimeoutStartSec=60
  TimeoutStopSec=60

  [Install]
  WantedBy=multi-user.target
  ```
- `systemd: state=started enabled=true daemon_reload=true`
- `wait_for` на появление сокета `/var/run/postgresql/.s.PGSQL.5432` (timeout 30 с)
- `meta: flush_handlers` — рестарт кластера, если конфигурация менялась
- Подготовка `remote_tmp` для пользователя `postgres`
- `CREATE EXTENSION IF NOT EXISTS` для каждого элемента из `pg_extensions`

### 4. `tune.yml`

- Рендер `/usr/local/bin/tune_after_install.sh` из шаблона
- Выполнение скрипта (`changed_when: false` — скрипт сам решает, менять ли конфиг)
- `meta: flush_handlers` — рестарт кластера при изменении конфигурации
- Ожидание готовности СУБД (`community.postgresql.postgresql_ping` с ретраями)
- Регистрация расширений через `community.postgresql.postgresql_ext`
  с параметром `login_db: postgres`

### 5. `report.yml`

- Сбор контрольной информации о кластере:
  - состояние `postgresql-custom.service` (`is-active`, `is-enabled`,
    `MainPID`, `NRestarts`)
  - маскирование дефолтных сервисов (`systemctl is-enabled` → `masked`)
  - процесс `postgres -D` (через `pgrep -u postgres -af 'postgres.*-D'`)
  - сокет `/var/run/postgresql/.s.PGSQL.5432`
  - `pg_isready`
  - 14 ключевых параметров `pg_settings` с человекочитаемым размером через
    `pg_size_pretty(setting * 8192)` для параметров с `unit = 8kB`
  - версия PostgreSQL
  - список расширений (`\dx`)
  - `pg_lsclusters` (с пояснением, что может быть пуст)
  - листинг `pg_data_dir` и `pg_log_dir`
- Вывод в лог AWX через `ansible.builtin.debug`
- Сохранение в `/tmp/postgresql_install.txt` с правами `0777`

## Переменные роли

### Основные

| Переменная                 | По умолчанию                                       | Описание                                              |
|----------------------------|----------------------------------------------------|-------------------------------------------------------|
| `pg_version`               | `"17"`                                             | Мажорная версия PostgreSQL                            |
| `pg_port`                  | `5432`                                             | Порт кластера                                         |
| `pg_service_user`          | `postgres`                                         | Владелец процессов и каталогов                        |
| `pg_service_group`         | `postgres`                                         | Группа владельца                                      |
| `pg_listen_addresses`      | `"*"`                                              | Адреса прослушивания                                  |
| `pg_max_connections`       | `100`                                              | Лимит подключений                                     |
| `pg_wal_keep_size`         | `"512MB"`                                          | Размер WAL, удерживаемого для репликации              |

### Каталоги

| Переменная                 | По умолчанию                                       | Описание                                              |
|----------------------------|----------------------------------------------------|-------------------------------------------------------|
| `pg_data_dir`              | `/data/pg_data`                                    | Каталог данных и конфигурации                         |
| `pg_wal_dir`               | `/wal/pg_wal`                                      | Каталог WAL                                           |
| `pg_log_dir`               | `/log/pg_log`                                      | Каталог журналов                                      |
| `pg_backup_dir`            | `/backup/pg_backup`                                | Каталог бэкапов                                       |
| `pg_config_dir`            | `{{ pg_data_dir }}`                                | Каталог конфигурации (совпадает с data)               |

### Память

| Переменная                 | По умолчанию                                       | Описание                                              |
|----------------------------|----------------------------------------------------|-------------------------------------------------------|
| `pg_ram_fraction`          | `"0.5"`                                            | Доля RAM для `shared_buffers` и `effective_cache_size`|
| `pg_shared_buffers`        | `{{ ansible_memtotal_mb * 0.5 }}MB`                | Вычисляется автоматически от фактического объёма RAM  |
| `pg_effective_cache_size`  | `{{ ansible_memtotal_mb * 0.5 }}MB`                | Вычисляется автоматически от фактического объёма RAM  |

### Расширения

| Переменная                            | По умолчанию                                       | Описание                                              |
|---------------------------------------|----------------------------------------------------|-------------------------------------------------------|
| `pg_shared_preload_libraries`         | `"pg_stat_statements, pg_wait_sampling"`           | Библиотеки, загружаемые при старте                    |
| `pg_extensions`                       | `[pg_stat_statements, pg_wait_sampling]`           | Расширения для `CREATE EXTENSION`                     |

### Пакеты

| Переменная                 | По умолчанию                                                                                          | Описание                    |
|----------------------------|-------------------------------------------------------------------------------------------------------|-----------------------------|
| `pg_packages`              | `[postgresql-17, postgresql-client-17, python3-psycopg2]`                                             | Основные пакеты             |
| `pg_extra_packages`        | `[postgresql-contrib-17, postgresql-17-pg-wait-sampling, zip, sysstat, procps]`                       | Дополнительные пакеты       |

### PGDG-репозиторий

| Переменная                 | По умолчанию                                                                  | Описание                |
|----------------------------|-------------------------------------------------------------------------------|-------------------------|
| `pgdg_key_url`             | `https://www.postgresql.org/media/keys/ACCC4CF8.asc`                          | URL ключа               |
| `pgdg_keyring_path`        | `/usr/share/postgresql-common/pgdg/apt.postgresql.org.asc`                    | Путь ключа              |
| `pgdg_sources_path`        | `/etc/apt/sources.list.d/pgdg.sources`                                        | Путь файла репозитория  |

### Параметры `postgresql.conf`

Полный список — в `defaults/main.yml`, секции `pg_base_conf_params` и
`pg_conf_params`. Ключевые:

```yaml
pg_base_conf_params:
  - { key: listen_addresses, value: "{{ pg_listen_addresses }}" }
  - { key: port,             value: "{{ pg_port }}" }
  - { key: data_directory,   value: "{{ pg_data_dir }}" }

pg_conf_params:
  shared_buffers: "{{ pg_shared_buffers }}"
  effective_cache_size: "{{ pg_effective_cache_size }}"
  max_connections: "{{ pg_max_connections }}"
  wal_keep_size: "{{ pg_wal_keep_size }}"
  shared_preload_libraries: "{{ pg_shared_preload_libraries }}"
  logging_collector: "on"
  log_directory: "{{ pg_log_dir }}"
  log_destination: "stderr"
  log_line_prefix: "%m| %d| %a| %u| %h| %p| %e| "
  hba_file: "{{ pg_data_dir }}/pg_hba.conf"
  ident_file: "{{ pg_data_dir }}/pg_ident.conf"
```

## Требования

### Целевые хосты

- Debian/Ubuntu (проверено на Debian 13)
- SSH-доступ с пользователем, имеющим `sudo` без пароля (или `become: yes`)
- Доступ в интернет к `apt.postgresql.org` и `www.postgresql.org`
- Свободное место: `/data` (≥ 10 GiB), `/wal` (≥ 5 GiB),
  `/log` (≥ 1 GiB), `/backup` (≥ 10 GiB)

### Ansible / AWX

- `ansible-core` 2.15+
- Коллекция `community.postgresql` (устанавливается из
  `collections/requirements.yml` в корне репозитория)
- Python 3 на целевых хостах

## Запуск

Через AWX:

```bash
awx projects sync test-bench -k --conf.host https://awx.local --conf.token <токен>
awx jobs launch install-postgresql-github -k --conf.host https://awx.local --conf.token <токен>
awx jobs monitor <job_id> -k --conf.host https://awx.local --conf.token <токен>
```

Ручной запуск:

```bash
cd test1/test_install
ansible-playbook -i inventory playbook_postgresql_install.yml
```

## Верификация после установки

```bash
# 1. Сервис
systemctl status postgresql-custom.service --no-pager
systemctl is-enabled postgresql-custom.service        # expected: enabled
systemctl is-enabled postgresql.service               # expected: masked
systemctl is-enabled postgresql@.service              # expected: masked

# 2. Процесс и сокет
ps -ef | grep '[p]ostgres -D'                         # ...-D /data/pg_data
ls -la /var/run/postgresql/.s.PGSQL.5432

# 3. Готовность СУБД
pg_isready                                            # accepting connections

# 4. Параметры конфигурации
sudo -u postgres psql -c "SHOW data_directory;"       # /data/pg_data
sudo -u postgres psql -c "SHOW config_file;"          # /data/pg_data/postgresql.conf
sudo -u postgres psql -c "SHOW hba_file;"             # /data/pg_data/pg_hba.conf
sudo -u postgres psql -c "SHOW ident_file;"           # /data/pg_data/pg_ident.conf
sudo -u postgres psql -c "SHOW shared_preload_libraries;"  # pg_stat_statements, pg_wait_sampling
sudo -u postgres psql -c "SHOW shared_buffers;"       # 1960MB (для 4 GiB RAM)
sudo -u postgres psql -c "SHOW effective_cache_size;" # 1960MB (для 4 GiB RAM)

# 5. Расширения
sudo -u postgres psql -c '\dx'
# pg_stat_statements, pg_wait_sampling, plpgsql

# 6. Файлы
ls -la /data/pg_data/postgresql.conf
ls -la /data/pg_data/pg_hba.conf
ls -la /data/pg_data/pg_ident.conf
ls -la /data/pg_data/PG_VERSION
ls -la /wal/pg_wal
ls -la /log/pg_log
ls -la /etc/postgresql/17/main/ 2>&1                  # пусто или отсутствует

# 7. Переживает перезагрузку
reboot
# после ребута:
systemctl status postgresql-custom.service --no-pager
sudo -u postgres psql -c 'SELECT 1;'
```

## Контрольный отчёт

После установки роль собирает контрольный отчёт и сохраняет его в двух местах:

1. **Лог AWX** — задача `Вывод контрольной информации о кластере в лог AWX`
   (`ansible.builtin.debug`)
2. **Файл на целевом хосте** — `/tmp/postgresql_install.txt` (права `0777`)

Отчёт включает 11 секций:

| # | Секция | Содержание |
|---|---|---|
| [1] | Systemd service | `is-active`, `is-enabled`, `MainPID`, `NRestarts` |
| [2] | Masked default services | `systemctl is-enabled` для `postgresql.service` и `postgresql@.service` |
| [3] | Processes | `pgrep -u postgres -af 'postgres.*-D'` |
| [4] | Socket | `/var/run/postgresql/.s.PGSQL.5432` |
| [5] | pg_isready | готовность принимать подключения |
| [6] | Configuration parameters | 14 параметров `pg_settings` с человекочитаемым размером |
| [7] | PostgreSQL version | `SELECT version()` |
| [8] | Installed extensions | `\dx` |
| [9] | pg_lsclusters | с пояснением, что может быть пуст |
| [10] | Data directory | `ls -la /data/pg_data` |
| [11] | Log directory | `ls -la /log/pg_log` |

Пример отчёта (Job 1008, `psql2`):

```
===================================================================
  PostgreSQL Installation Report
  Host:      psql2
  Timestamp: 2026-12-15 12:03:11 MSK
===================================================================

--- [1] Systemd service postgresql-custom.service ---
  is-active:  active
  is-enabled: enabled
  MainPID:    19407
  NRestarts:  0

--- [2] Masked default services ---
  postgresql.service:   masked
  postgresql@.service:  masked
  (expected: masked)

--- [3] Processes (postgres -D) ---
19407 /usr/lib/postgresql/17/bin/postgres -D /data/pg_data

--- [4] Socket ---
srwxrwxrwx 1 postgres postgres 0 Dec 15 12:03 /var/run/postgresql/.s.PGSQL.5432

--- [5] pg_isready ---
/var/run/postgresql:5432 - accepting connections

--- [6] Configuration parameters ---
  config_file = /data/pg_data/postgresql.conf
  data_directory = /data/pg_data
  effective_cache_size = 250880 8kB (1960 MB)
  hba_file = /data/pg_data/pg_hba.conf
  ident_file = /data/pg_data/pg_ident.conf
  listen_addresses = *
  log_destination = stderr
  log_directory = /log/pg_log
  logging_collector = on
  max_connections = 100
  port = 5432
  shared_buffers = 250880 8kB (1960 MB)
  shared_preload_libraries = pg_stat_statements, pg_wait_sampling
  wal_keep_size = 512 MB

--- [7] PostgreSQL version ---
  PostgreSQL 17.12 (Debian 17.12-1.pgdg13+1) on x86_64-pc-linux-gnu, ...

--- [8] Installed extensions ---
 pg_stat_statements | 1.11 | public     | ...
 pg_wait_sampling   | 1.1  | public     | ...
 plpgsql            | 1.0  | pg_catalog | ...

--- [9] pg_lsclusters ---
  NOTE: pg_lsclusters may be empty because cluster configs were moved to
        /data/pg_data. Real state — see sections [1] and [3].

--- [10] Data directory: /data/pg_data ---
  PG_VERSION, postgresql.conf, pg_hba.conf, pg_ident.conf, pg_wal -> /wal/pg_wal, ...

--- [11] Log directory: /log/pg_log ---
  postgresql-2026-12-15_120307.log

===================================================================
  End of report
===================================================================
```

## Известные особенности

- **Кластер не регистрируется в `pg_lsclusters`** после переноса конфигурации
  в `pg_data_dir` — это ожидаемо, управление выполняется через
  `systemctl status postgresql-custom.service`. Секция `[9]` отчёта содержит
  пояснение.
- **`logging_collector = on`** требует, чтобы `postgres` имел права на запись
  в `pg_log_dir` — роль проверяет это явно (`test -w` от пользователя `postgres`).
- **`hba_file` и `ident_file`** должны быть явно указаны в `postgresql.conf`,
  иначе PostgreSQL ищет их в `/etc/postgresql/17/main/` и падает с `FATAL`.
  Роль добавляет оба параметра в `pg_conf_params`.
- **`shared_buffers` и `effective_cache_size`** вычисляются как 50% RAM хоста
  при каждом прогоне; при изменении объёма RAM достаточно перезапустить playbook.
- **`dpkg_options: force-confdef,force-confold`** используется при установке
  пакетов, чтобы `apt` не перезаписал `createcluster.conf`.
- **Повторный запуск** на уже настроенном хосте не пересоздаёт кластер и
  не меняет конфигурацию (идемпотентность). `changed_when` выставлен корректно
  для всех задач с побочными эффектами.
- **`Type=forking` + `pg_ctl start`** в unit-файле: systemd ждёт, пока `pg_ctl`
  вернёт 0 (postmaster создал PID и сокет). Если postgres падает при старте,
  systemd показывает `Failed to start`, а не крутит бесконечный рестарт.
- **`wait_for` на сокет** после запуска сервиса: если postgres не поднялся,
  ошибка будет на этой задаче, а не на `CREATE EXTENSION`
  (внятное сообщение вместо `connection refused`).
- **Задача `tune_after_install.sh`** выполняется при каждом прогоне
  (`changed_when: false`), сам скрипт решает, нужно ли менять конфиг.
- **`remote_tmp` для `postgres`** создаётся явной задачей до `become_user: postgres`,
  чтобы не было warning от Ansible.
- **Токены AWX** не хранятся в репозитории; PAT GitHub для push — с ограниченным
  сроком.

## Проверено

- ✅ Job 1008 (`psql2`) — `failed=0`, `changed=13`, `ok=48`, `skipped=4`
- ✅ Все 14 параметров конфигурации применены
- ✅ Расширения `pg_stat_statements`, `pg_wait_sampling`, `plpgsql` созданы
- ✅ Сокет и `pg_isready` подтверждают готовность
- ✅ Сервис переживает `reboot` (проверено на Job 993/1003)
- ✅ Контрольный отчёт в AWX и в `/tmp/postgresql_install.txt` с правами `0777`
```
