# config_change — автоматизация изменения конфигурационных параметров PostgreSQL через AWX

Ansible-сценарий для централизованного изменения параметров PostgreSQL на целевых хостах через AWX. Читает список изменяемых параметров из отдельного Inventory (`NEW_CONFIG`), проверяет корректность значений через `pg_settings`, делает резервные копии конфигураций, применяет изменения через `ALTER SYSTEM SET`, при необходимости перезапускает кластер и формирует протокольный файл.

---

## Содержание

- [Возможности](#возможности)
- [Архитектура](#архитектура)
- [Структура каталога](#структура-каталога)
- [Требования](#требования)
- [Настройка AWX](#настройка-awx)
  - [Inventory NEW_CONFIG](#inventory-new_config)
  - [Custom Credential Type AWX API](#custom-credential-type-awx-api)
  - [Credential AWX API Token for NEW_CONFIG](#credential-awx-api-token-for-new_config)
  - [Job Template](#job-template)
- [Переменные](#переменные)
- [Как это работает](#как-это-работает)
- [Пример запуска](#пример-запуска)
- [Формат протокольного файла](#формат-протокольного-файла)
- [Идемпотентность](#идемпотентность)
- [Архитектурные решения](#архитектурные-решения)
- [Диагностика и устранение неполадок](#диагностика-и-устранение-неполадок)
- [Ограничения](#ограничения)

---

## Возможности

- **Чтение параметров из отдельного Inventory AWX (`NEW_CONFIG`)** — список изменяемых параметров не хранится в плейбуке и не вводится при каждом запуске. Изменения параметров выполняются правкой переменных Inventory.
- **Автоматическая валидация значений по `pg_settings`** — перед применением проверяется существование параметра, его тип (`vartype`), допустимость значения (с поддержкой суффиксов единиц: `kB`, `MB`, `GB`, `s`, `min`, `h` и т.д.).
- **Определение необходимости рестарта кластера** — по полю `context` параметра в `pg_settings` (`postmaster` требует рестарта, `sighup`/`user` применяются через `SELECT pg_reload_conf()`).
- **Резервное копирование** — перед изменением сохраняются `postgresql.conf` и `postgresql.auto.conf` с временной меткой.
- **Применение через `ALTER SYSTEM SET`** — изменения пишутся в `postgresql.auto.conf`, а не в основной `postgresql.conf`.
- **Условный рестарт через `pg_ctl`** — рестарт выполняется **только** если хотя бы один параметр требует рестарта (`restart_required: true`); после рестарта — ожидание готовности через `postgresql_ping`.
- **Управление PostgreSQL вне systemd** — кластер управляется через `pg_ctl` (архитектурное решение стенда). Systemd-юнит останавливается и отключается, чтобы исключить случайные конфликты.
- **Протоколирование** — итоговый файл `/tmp/config_change.txt` с правами `0777`, содержащий строки вида `"параметр" HAS BEEN CHANGED FROM "старое" TO "новое"`.
- **Идемпотентность** — повторный запуск с теми же значениями не вызывает изменений и рестартов.

---

## Архитектура

```
┌─────────────────────────────────────────────────────────────────────────┐
│ AWX (Kubernetes, AWX Operator)                                          │
│                                                                         │
│  Job Template: 6-test-bench-config_change-GitHub                        │
│    Inventory: psql-nodes (целевые хосты PostgreSQL)                     │
│    Credentials:                                                         │
│      - SSH: CMDB (доступ на psql2)                                      │
│      - AWX API Token for NEW_CONFIG (awx_host + awx_token)              │
│    Variables: --- (пусто)                                               │
│                                                                         │
│  Inventory NEW_CONFIG (id=8)                                            │
│    variables:                                                           │
│      pg_config_changes:                                                 │
│        work_mem: "64MB"                                                 │
│        shared_buffers: "1GB"                                            │
│                                                                         │
│  EE pod (ansible-runner)                                                │
│    ├─ pre_tasks: запрос к AWX API (awx_host) → читает NEW_CONFIG        │
│    ├─ role postgresql_config (на psql2 через SSH)                       │
│    │    ├─ systemd: stop/disable postgresql-custom.service              │
│    │    ├─ pg_ctl status / start (если нужно)                           │
│    │    ├─ validate: SELECT из pg_settings                              │
│    │    ├─ backup: postgresql.conf.bak.* / postgresql.auto.conf.bak.*   │
│    │    ├─ apply: ALTER SYSTEM SET + pg_reload_conf()                   │
│    │    ├─ pg_ctl restart (только если restart_required=true)           │
│    │    └─ report: /tmp/config_change.txt (mode 0777)                   │
└─────────────────────────────────────────────────────────────────────────┘
                          │
                          │ SSH (SSH: CMDB) → psql2
                          ▼
┌─────────────────────────────────────────────────────────────────────────┐
│ psql2                                                                   │
│   PostgreSQL 17.12 (Debian), data dir /data/pg_data                     │
│   Управление: pg_ctl (вне systemd)                                      │
│   Аутентификация: peer (Unix-сокет /var/run/postgresql, become_user     │
│   postgres)                                                             │
└─────────────────────────────────────────────────────────────────────────┘
```

**Ключевая идея**: список изменяемых параметров хранится в отдельном Inventory `NEW_CONFIG`, а не в `Extra Vars` Job Template. Плейбук на этапе `pre_tasks` читает этот Inventory через AWX REST API. Параметры доступа к API (`awx_host`, `awx_token`) передаются через Custom Credential с `injectors.extra_vars` — как `SSH: CMDB` для SSH. Поле **Variables** Job Template остаётся пустым.

---

## Структура каталога

```
test1/config_change/
├── config_change.yml                              # Точка входа (playbook)
└── roles/
    └── postgresql_config/
        ├── defaults/
        │   └── main.yml                           # Значения по умолчанию
        ├── handlers/
        │   └── main.yml                           # Пуст (рестарт в apply.yml)
        └── tasks/
            ├── main.yml                           # Диспетчер задач роли
            ├── validate.yml                       # Валидация по pg_settings
            ├── backup.yml                         # Резервные копии
            ├── apply.yml                          # ALTER SYSTEM SET + рестарт
            └── report.yml                         # Протокольный файл
```

В корне проекта `1-test-bench-GitHub`:

```
collections/
└── requirements.yml                               # community.postgresql
```

---

## Требования

### Целевые хосты

| Компонент | Требование |
|---|---|
| ОС | Debian / Ubuntu (протестировано на Debian 13) |
| PostgreSQL | 17.x (протестировано на 17.12) |
| Data dir | `/data/pg_data` (или переопределяется через `pg_data_dir`) |
| Управление кластером | `pg_ctl` (вне systemd) |
| pg_ctl | `/usr/lib/postgresql/17/bin/pg_ctl` (определяется автоматически) |
| Аутентификация | `local all all peer` в `pg_hba.conf` |
| Unix-сокет | `/var/run/postgresql/.s.PGSQL.5432` |
| ОС-пользователь PostgreSQL | `postgres` (UID/GID 983) |
| Пользователь БД | `postgres` (суперпользователь) |

### AWX / Ansible

| Компонент | Требование |
|---|---|
| AWX | 24.6.1 (протестировано) |
| Ansible | 2.16+ |
| Execution Environment | `AWX EE (latest)` с коллекцией `community.postgresql` |
| Доступ из EE к AWX API | внутренний сервис `http://awx-demo-service.awx.svc.cluster.local` |
| Библиотеки в EE | Python `psycopg2` (входит в `community.postgresql`) |

### Проект Git

- `collections/requirements.yml` с коллекцией `community.postgresql`
- В настройках проекта AWX включено **Update Revision on Launch**

---

## Настройка AWX

### Inventory NEW_CONFIG

**Resources → Inventories → Add**

- **Name**: `NEW_CONFIG`
- **Organization**: `Default`
- **Description**: `Новые значения конфигурационных параметров`
- **Hosts**: пусто (Inventory используется только как хранилище переменных)

**Variables**:

```yaml
---
pg_config_changes:
  work_mem: "64MB"
  shared_buffers: "1GB"
```

> **Важно**: `pg_config_changes` — словарь вида `{ "наименование параметра": "новое значение" }`. Значения пишутся в кавычках как строки; единицы измерения (`kB`, `MB`, `GB`, `s`, `min`, `h`, `d`) поддерживаются.

### Custom Credential Type AWX API

**Administration → Credential Types → Add**

- **Name**: `AWX API (NEW_CONFIG)`
- **Description**: `Host и токен для чтения Inventory NEW_CONFIG через AWX API`
- **Kind**: `Cloud`

**Input configuration**:

```json
{
  "fields": [
    {
      "id": "awx_host",
      "type": "string",
      "label": "AWX Host",
      "help_text": "Адрес AWX API, доступный из Execution Environment (например, http://awx-demo-service.awx.svc.cluster.local)"
    },
    {
      "id": "awx_token",
      "type": "string",
      "label": "AWX Token",
      "secret": true
    }
  ],
  "required": ["awx_host", "awx_token"]
}
```

**Injector configuration**:

```json
{
  "extra_vars": {
    "awx_host": "{{ awx_host }}",
    "awx_token": "{{ awx_token }}"
  }
}
```

После создания — **Save**.

### Credential AWX API Token for NEW_CONFIG

**Resources → Credentials → Add**

- **Name**: `AWX API Token for NEW_CONFIG`
- **Organization**: `Default`
- **Credential Type**: `AWX API (NEW_CONFIG)`
- **AWX Host**: `http://awx-demo-service.awx.svc.cluster.local`
- **AWX Token**: полный 40-символьный токен

**Как получить токен**:

1. **Access → Users → admin → Tokens → Add**
2. **Description**: `for NEW_CONFIG reads`
3. **Scope**: `read` (или `write`)
4. **Save**, скопировать значение целиком (токен показывается один раз)
5. Проверить длину: `echo -n "<TOKEN>" | wc -c` → должно быть `40`

Проверка работоспособности токена:

```bash
curl -sS -k -H "Authorization: Bearer <TOKEN>" \
  "https://awx.local/api/v2/me/" | jq '.results[0].username, .results[0].is_superuser'
```

Ожидается: `"admin"`, `true`.

### Job Template

**Templates → Add → Job Template**

| Поле | Значение |
|---|---|
| Name | `6-test-bench-config_change-GitHub` |
| Job Type | `Run` |
| Inventory | `psql-nodes` |
| Project | `1-test-bench-GitHub` |
| Playbook | `test1/config_change/config_change.yml` |
| Execution Environment | `AWX EE (latest)` |
| Credentials | `SSH: CMDB`, `AWX API Token for NEW_CONFIG` |
| Enabled Options | `Privilege Escalation` |
| Variables | `---` (пусто) |
| Verbosity | `0 (Normal)` (для отладки `1` или `2`) |

> **Не добавляйте** `awx_host` / `awx_token` в **Variables** Job Template — они приходят из Credential. Поле **Variables** должно оставаться пустым.

---

## Переменные

### `roles/postgresql_config/defaults/main.yml`

| Переменная | По умолчанию | Описание |
|---|---|---|
| `pg_data_dir` | `/data/pg_data` | Каталог данных PostgreSQL (переопределяется через Survey / Inventory) |
| `pg_os_user` | `postgres` | ОС-пользователь, от которого управляется СУБД |
| `pg_login_user` | `postgres` | Пользователь БД |
| `pg_login_db` | `postgres` | База для подключения |
| `pg_login_unix_socket` | `/var/run/postgresql` | Unix-сокет (peer-аутентификация) |
| `pg_ctl_bin` | `""` (автоопределение) | Путь к `pg_ctl` |
| `pg_logfile` | `{{ pg_data_dir }}/logfile` | Лог-файл `pg_ctl` |
| `pg_manage_systemd_unit` | `true` | Останавливать/отключать systemd-юнит |
| `pg_systemd_unit` | `postgresql-custom.service` | Имя systemd-юнита |
| `pg_config_changes` | `{}` | Список изменяемых параметров (из Inventory `NEW_CONFIG`) |

### Переменные `config_change.yml` (pre_tasks)

| Переменная | Значение | Источник |
|---|---|---|
| `new_config_inventory_name` | `NEW_CONFIG` | задано в `vars:` |
| `awx_validate_certs` | `false` | задано в `vars:` |
| `awx_host` | URL AWX API | Credential `AWX API Token for NEW_CONFIG` |
| `awx_token` | Bearer-токен | Credential `AWX API Token for NEW_CONFIG` |
| `pg_data_dir` | путь к data dir | defaults роли / Survey / Inventory |

### Переменные Inventory `NEW_CONFIG`

```yaml
pg_config_changes:
  <имя_параметра>: "<новое_значение>"
```

Примеры допустимых значений:

```yaml
pg_config_changes:
  work_mem: "64MB"                 # vartype=integer, unit=kB
  shared_buffers: "1GB"            # vartype=integer, unit=8kB, context=postmaster
  checkpoint_timeout: "600"        # vartype=integer, unit=s, context=sighup
  checkpoint_warning: "60"         # vartype=integer, unit=s, context=sighup
  max_connections: "200"           # vartype=integer, context=postmaster
  log_min_duration_statement: "500ms"
  autovacuum: "on"                 # vartype=bool
```

---

## Как это работает

### Этап 1. `pre_tasks` в `config_change.yml`

1. **Проверка `awx_host` / `awx_token`** — assert, что переменные пришли из Credential.
2. **Проверка доступности AWX API из EE** — `GET {{ awx_host }}/api/v2/ping/` (с `become: false`, `delegate_to: localhost`, `run_once: true`).
3. **Поиск Inventory `NEW_CONFIG`** — `GET /api/v2/inventories/?name=NEW_CONFIG` (с `Authorization: Bearer {{ awx_token }}`, `no_log: true`).
4. **Чтение переменных Inventory** — `GET /api/v2/inventories/<id>/` → из `variables` извлекается `pg_config_changes`.
5. **Распространение `pg_config_changes`** на все целевые хосты через `set_fact`.
6. **Assert, что `pg_config_changes` не пуст**.

### Этап 2. Роль `postgresql_config`

#### `tasks/main.yml`

1. **Остановка/отключение systemd-юнита** `postgresql-custom.service` (`state: stopped`, `enabled: false`) — управление PostgreSQL переводится на `pg_ctl`.
2. **Автоопределение `pg_ctl_bin`** — `ls /usr/lib/postgresql/*/bin/pg_ctl | sort -V | tail -1`.
3. **Проверка статуса PostgreSQL** — `pg_ctl -D /data/pg_data status`.
4. **Запуск PostgreSQL**, если остановлен — `pg_ctl -D /data/pg_data -l /data/pg_data/logfile -w start`.
5. **Проверка готовности** — `community.postgresql.postgresql_ping` (retries=10, delay=2).
6. **Включение подзадач**: `validate.yml` → `backup.yml` → `apply.yml` → `report.yml`.

#### `tasks/validate.yml`

1. **Запрос к `pg_settings`** через `postgresql_query` (с `become_user: postgres`, `positional_args: [pg_config_changes.keys() | list]`):

   ```sql
   SELECT name, setting, unit, context, vartype, min_val, max_val, pending_restart
   FROM pg_settings
   WHERE name = ANY(%s)
   ```

2. **Валидация каждого параметра** по `vartype`:
   - `integer`: regex `^[0-9]+(\s*(B|kB|MB|GB|TB|ms|s|min|h|d))?$`
   - `real`: `^[0-9.]+(\s*(B|kB|MB|GB|TB|ms|s|min|h|d))?$`
   - `bool`: `['on', 'off', 'true', 'false']`
   - `string`: любая строка
3. **Assert**, что все параметры прошли валидацию.

#### `tasks/backup.yml`

Создание резервных копий:

- `/data/pg_data/postgresql.conf.bak.<ISO_BASIC>` (mode `0640`, owner `postgres`)
- `/data/pg_data/postgresql.auto.conf.bak.<ISO_BASIC>`

#### `tasks/apply.yml`

1. **Применение параметров через `postgresql_alter_system`** (цикл по `pg_config_changes | dict2items`, `become_user: postgres`).
   - Пропускается, если новое значение совпадает с текущим.
   - Модуль сам выполняет `ALTER SYSTEM SET "param" = 'value'` и `SELECT pg_reload_conf()`.
   - Возвращает `restart_required: true/false` в зависимости от `context` параметра.
2. **Определение флага `pg_restart_required_flag`** — `true`, если хотя бы один параметр вернул `restart_required: true`.
3. **Рестарт через `pg_ctl`**, только если `pg_restart_required_flag=true`:

   ```
   /usr/lib/postgresql/17/bin/pg_ctl -D /data/pg_data -l /data/pg_data/logfile -m fast -w restart
   ```

4. **Ожидание готовности** через `postgresql_ping` (retries=15, delay=3), только если был рестарт.

#### `tasks/report.yml`

Формирование протокольного файла `/tmp/config_change.txt`:

- Строка для каждого параметра: `"<param>" HAS BEEN CHANGED FROM "<старое>" TO "<новое>"`
- `mode: '0777'`, owner/group `postgres`
- Файл создаётся только при наличии изменений (`when: report_lines | length > 0`)

---

## Пример запуска

### Успешный Job (Job 1159)

```
PLAY [Изменение конфигурационных параметров PostgreSQL] ************************

TASK [Gathering Facts] *********************************************************
ok: [psql2]

TASK [Проверка обязательных переменных AWX API] ********************************
ok: [psql2] => {"msg": "All assertions passed"}

TASK [Проверка доступности AWX API из Execution Environment] *******************
ok: [psql2 -> localhost] => {"status": 200, "msg": "OK (482 bytes)"}

...
TASK [Установить pg_config_changes на все целевые хосты] ***********************
ok: [psql2] => {"ansible_facts": {"pg_config_changes": {"shared_buffers": "1GB", "work_mem": "64MB"}}}

TASK [postgresql_config : Остановить systemd-юнит postgresql-custom.service] ***
ok: [psql2] => {"ActiveState": "inactive", "SubState": "dead", "NRestarts": 0}

TASK [postgresql_config : Найти pg_ctl в /usr/lib/postgresql] ******************
ok: [psql2] => {"stdout": "/usr/lib/postgresql/17/bin/pg_ctl"}

TASK [postgresql_config : Проверить статус PostgreSQL через pg_ctl] ************
ok: [psql2] => {"stdout": "pg_ctl: server is running (PID: 921284)"}

TASK [postgresql_config : Проверка, что PostgreSQL отвечает (pg_isready)] ******
ok: [psql2] => {"is_available": true, "server_version": {"full": "17.12"}}

TASK [postgresql_config : Получение метаданных параметров из pg_settings] ******
ok: [psql2] => {"rowcount": 2, "query_result": [
    {"name": "shared_buffers", "setting": "250880", "unit": "8kB", "context": "postmaster", "vartype": "integer"},
    {"name": "work_mem", "setting": "32768", "unit": "kB", "context": "user", "vartype": "integer"}
]}

TASK [postgresql_config : Проверка каждого параметра] **************************
ok: [psql2] => (item=shared_buffers)
ok: [psql2] => (item=work_mem)

TASK [postgresql_config : Зафиксировать, что все параметры прошли валидацию] ***
ok: [psql2] => {"msg": "All assertions passed"}

TASK [postgresql_config : Создание резервных копий файлов конфигурации] ********
changed: [psql2] => (item=postgresql.conf) => {"dest": "/data/pg_data/postgresql.conf.bak.20261217T152318"}
changed: [psql2] => (item=postgresql.auto.conf) => {"dest": "/data/pg_data/postgresql.auto.conf.bak.20261217T152318"}

TASK [postgresql_config : Применение параметров через ALTER SYSTEM SET] ********
changed: [psql2] => (item={'key': 'work_mem', 'value': '64MB'}) => {
    "executed_queries": ["ALTER SYSTEM SET \"work_mem\" = '64MB'", "SELECT pg_reload_conf()"],
    "restart_required": false
}
changed: [psql2] => (item={'key': 'shared_buffers', 'value': '1GB'}) => {
    "executed_queries": ["ALTER SYSTEM SET \"shared_buffers\" = '1GB'", "SELECT pg_reload_conf()"],
    "restart_required": true
}

TASK [postgresql_config : Определить, нужен ли рестарт кластера] ***************
ok: [psql2] => {"ansible_facts": {"pg_restart_required_flag": true}}

TASK [postgresql_config : Перезапустить PostgreSQL через pg_ctl] ***************
changed: [psql2] => {"stdout": "waiting for server to shut down.... done\nserver stopped\nwaiting for server to start.... done\nserver started"}

TASK [postgresql_config : Дождаться готовности PostgreSQL после рестарта] ******
ok: [psql2] => {"attempts": 1, "is_available": true, "server_version": {"full": "17.12"}}

TASK [postgresql_config : Формирование содержимого протокола] ******************
ok: [psql2] => (item=work_mem) => {"report_lines": ["work_mem HAS BEEN CHANGED FROM \"32768\" TO \"64MB\""]}
ok: [psql2] => (item=shared_buffers) => {"report_lines": [..., "shared_buffers HAS BEEN CHANGED FROM \"250880\" TO \"1GB\""]}

TASK [postgresql_config : Запись протокольного файла] **************************
changed: [psql2] => {"dest": "/tmp/config_change.txt", "mode": "0777", "size": 104}

PLAY RECAP *********************************************************************
psql2                      : ok=31   changed=4    unreachable=0    failed=0    skipped=2
```

### Проверка на `psql2`

```sql
postgres=# SHOW shared_buffers;
 shared_buffers
----------------
 1GB

postgres=# SHOW work_mem;
 work_mem
----------
 64MB
```

```bash
$ cat /tmp/config_change.txt
work_mem HAS BEEN CHANGED FROM "32768" TO "64MB"
shared_buffers HAS BEEN CHANGED FROM "250880" TO "1GB"
```

---

## Формат протокольного файла

Файл: `/tmp/config_change.txt`, права `0777`, owner `postgres:postgres`.

Формат строки:

```
<имя_параметра> HAS BEEN CHANGED FROM "<старое_значение>" TO "<новое_значение>"
```

Особенности:

- **Старое значение** — из `pg_settings.setting` (в единицах `pg_settings.unit`).
  Например, для `shared_buffers` (`unit=8kB`) `setting=250880` означает ~1.96 GB, но в протокол пишется «сырое» число.
- **Новое значение** — как задано в `pg_config_changes` (например, `"1GB"`).
- Строки формируются только для фактически изменённых параметров (при идемпотентном запуске файл не перезаписывается).

---

## Идемпотентность

При повторном запуске с теми же значениями:

| Этап | Поведение |
|---|---|
| `validate` | Запрос к `pg_settings` выполняется, значения валидны |
| `backup` | **Резервные копии создаются каждый раз** с новой временной меткой |
| `apply` | Все параметры пропускаются (`when item.value != current`) — `changed=false` |
| `pg_restart_required_flag` | `false` |
| `pg_ctl restart` | **skipped** |
| `postgresql_ping` | **skipped** |
| `report` | `report_lines` пустой → `/tmp/config_change.txt` не перезаписывается |

> **Примечание**: `backup.yml` не идемпотентен (создаёт копии каждый запуск). Если требуется избегать лишних копий, добавьте условие на отличие текущих значений от новых.

---

## Архитектурные решения

### 1. Хранение параметров в отдельном Inventory `NEW_CONFIG`

**Почему не через Survey / Extra Vars?**

- Список параметров можно редактировать без перевыпуска Job Template.
- История изменений — в истории Inventory.
- Единая точка правды для всех шаблонов, использующих эти параметры.

**Как плейбук получает данные?**

Через AWX REST API (`pre_tasks`):
- `GET /api/v2/inventories/?name=NEW_CONFIG` → id инвентаря
- `GET /api/v2/inventories/<id>/` → поле `variables` содержит YAML с `pg_config_changes`

**Доступ к API** — через Custom Credential с `injectors.extra_vars`:
- `awx_host` и `awx_token` попадают в контекст плейбука как обычные переменные;
- хранятся в зашифрованном виде (поле `awx_token: secret: true`);
- поле **Variables** Job Template остаётся пустым (как у шаблона `1-test-bench-postgres install-GitHub`).

### 2. Управление PostgreSQL через `pg_ctl` (вне systemd)

**Проблема, которую решает архитектура**: systemd-юнит `postgresql-custom.service` не отслеживает реальный процесс postmaster (PID 921284, запущенный 16.12.2025). Попытка `systemctl restart` приводит к циклу `auto-restart` (`NRestarts: 79`, `ActiveState: activating`, `SubState: auto-restart`) из-за `lock file "postmaster.pid" already exists`.

**Решение**:

1. Роль **останавливает и отключает** systemd-юнит (`state: stopped, enabled: false`).
2. Управление кластером переводится на `pg_ctl`:
   - статус: `pg_ctl -D /data/pg_data status`
   - запуск: `pg_ctl -D /data/pg_data -l /data/pg_data/logfile -w start`
   - рестарт: `pg_ctl -D /data/pg_data -l /data/pg_data/logfile -m fast -w restart`
3. Проверка готовности — через `postgresql_ping` (не полагаемся на systemd `active (running)`).

**Последствия**:

- После `reboot` PostgreSQL не поднимется автоматически. Нужны cron `@reboot`, oneshot-юнит без `Restart=on-failure`, или внешний оркестратор.
- systemd-юнит `postgresql-custom.service` остаётся в `/etc/systemd/system/`, но `disabled` и `inactive`. Рекомендуется дополнительно **маскировать** (`systemctl mask`) или удалить файл, чтобы исключить случайный `systemctl start`.

### 3. Рестарт только при `restart_required: true`

Модуль `community.postgresql.postgresql_alter_system` возвращает `restart_required` для каждого параметра:
- `context: sighup` (`work_mem`, `checkpoint_timeout`, `checkpoint_warning`) → `false`, применяется через `pg_reload_conf()`
- `context: postmaster` (`shared_buffers`, `max_connections`, `wal_level`) → `true`, требуется рестарт

В Job 1149 handler `systemctl restart` вызывался безусловно при `changed=true` — это привело к циклу systemd. В текущей версии:
- рестарт выполняется **явной задачей** в `apply.yml` с условием `pg_restart_required_flag | bool`;
- handlers пусты.

### 4. Валидация значений по `pg_settings`

Перед `ALTER SYSTEM SET` проверяется:
- параметр существует (иначе `ALTER SYSTEM SET` вернёт ошибку);
- значение соответствует `vartype` (`integer`, `real`, `bool`, `string`);
- для `integer`/`real` допускаются суффиксы единиц (`kB`, `MB`, `GB`, `s`, `ms`, `min`, `h`, `d`).

Это предотвращает ошибочные значения вроде `"abc"` для `work_mem` и позволяет задавать значения в удобных единицах (`"64MB"` вместо `"65536"`).

---

## Диагностика и устранение неполадок

### Ошибка: `Peer authentication failed for user "postgres"`

**Причина**: `community.postgresql.*` подключается через Unix-сокет от имени `root` (так как `become: true` на play). PostgreSQL для `local` соединений требует совпадения ОС-пользователя с именем роли (`peer`).

**Решение**: добавить `become: true` + `become_user: "{{ pg_os_user }}"` (по умолчанию `postgres`) на задачи с `community.postgresql.*`.

### Ошибка: `/bin/sh: line 1: sudo: command not found` (в EE)

**Причина**: `become: true` наследуется задачами с `delegate_to: localhost`, но в EE-поде нет `sudo`.

**Решение**: на все задачи с `delegate_to: localhost` добавить `become: false`.

### Ошибка: `lock file "postmaster.pid" already exists`

**Причина**: systemd пытается запустить второй postmaster, пока первый жив (вне systemd).

**Решение** (на `psql2` вручную, один раз):

```bash
systemctl stop postgresql-custom.service
systemctl disable postgresql-custom.service
systemctl reset-failed postgresql-custom.service
systemctl show postgresql-custom.service -p ActiveState -p SubState -p NRestarts
# ActiveState=inactive, SubState=dead, NRestarts не растёт
```

Роль делает это автоматически (задача `Остановить systemd-юнит ...`), но при первом запуске после сбоя ручная проверка полезна.

### Ошибка: `there is no parameter $1` в `postgresql_query`

**Причина**: в `query` используется `%s`, но не передан `positional_args`.

**Решение**: передать `positional_args: ["{{ pg_config_changes.keys() | list }}"]`.

### Ошибка: `community.postgresql.postgresql_alter_system not found`

**Причина**: коллекция `community.postgresql` не установлена в EE.

**Решение**: добавить `collections/requirements.yml` в корень проекта и включить **Update Revision on Launch** в настройках проекта AWX:

```yaml
collections:
  - name: community.postgresql
```

### Warning: `Conditional result was of type 'str'`

**Причина**: `when` с `regex_search` возвращает строку, а не bool.

**Решение**: использовать `is not none`:

```yaml
when:
  - item.vartype == 'integer' and (new_value | string | regex_search(re_int)) is not none
```

### Warning: `ANSIBLE_COLLECTIONS_PATHS option ... deprecated`

**Причина**: внутренняя конфигурация `AWX EE (latest)`.

**Решение**: не критично, на работу не влияет. Устраняется только пересборкой EE-образа.

### Ошибка: `Could not resolve host: awx.local` из EE

**Причина**: EE-под не наследует `/etc/hosts` хоста, а внешний домен не резолвится в кластере.

**Решение**: в Credential `AWX API Token for NEW_CONFIG` указать внутренний адрес сервиса:

```
http://awx-demo-service.awx.svc.cluster.local
```

Проверка из пода `awx-demo-web`:

```bash
kubectl -n awx exec -it deploy/awx-demo-web -- \
  curl -sS -o /dev/null -w "HTTP:%{http_code}\n" \
  http://awx-demo-service.awx.svc.cluster.local/api/v2/ping/
# Ожидается: HTTP:200
```

### Ошибка: `401 Unauthorized` при чтении Inventory

**Причина**: токен усечён при копировании или просрочен.

**Решение**: пересоздать токен (**Access → Users → admin → Tokens → Add**) и проверить длину:

```bash
echo -n "<TOKEN>" | wc -c
# 40
```

### Ошибка: `count: 0` при запросе Inventory `NEW_CONFIG`

**Причина**: у пользователя-владельца токена нет прав на чтение инвентаря, либо имя отличается (регистр).

**Решение**: **Inventories → NEW_CONFIG → Access → Add** → пользователь `admin` (или владелец токена) → роль **Read**.

### Ошибка: `pg_config_changes не задана или пуста`

**Причина**: в Inventory `NEW_CONFIG` поле **Variables** пустое.

**Решение**: добавить переменную (см. раздел [Inventory NEW_CONFIG](#inventory-new_config)).

---

## Ограничения

- **Автозапуск PostgreSQL после `reboot`** не настроен (архитектура `pg_ctl` вне systemd). Требуется дополнительный механизм (cron `@reboot`, oneshot-юнит, внешний оркестратор).
- **`backup.yml` не идемпотентен** — резервные копии создаются при каждом запуске.
- **Старое значение в протоколе** — «сырое» `pg_settings.setting` в единицах `pg_settings.unit`. Для читаемости можно нормализовать в `report.yml` (например, `"250880 8kB"`).
- **Формат протокола**: `"param" HAS BEEN CHANGED FROM "old" TO "new"` — имя параметра без кавычек. Если требуется `"param" CHENGED FROM "old" TO "new"` (буквально по ТЗ), скорректировать `report.yml`.
- **Только параметры из `pg_settings`** — нельзя менять параметры, не входящие в `pg_settings` (например, `hba_file`, `ident_file` и т.п.).
- **Один PostgreSQL-кластер на хост** — роль предполагает единственный кластер в `pg_data_dir`. Для нескольких кластеров потребуется параметризация `pg_data_dir` по хостам.

---

## Связанные сценарии

- `test1/test_install/playbook_postgresql_install.yml` — установка PostgreSQL на целевые хосты (шаблон `1-test-bench-postgres install-GitHub`). Используется как образец структуры каталога и модели работы с Inventory / Credential.

---

## История изменений

| Версия | Изменения |
|---|---|
| 1.0 | Первичная реализация: валидация, backup, ALTER SYSTEM SET, systemd рестарт, протокол |
| 1.1 | `become_user: postgres` для peer-auth; `positional_args` для `ANY(%s)` |
| 1.2 | Regex валидации с единицами; `is not none` (устранение deprecation warning); рестарт только при `restart_required` |
| 1.3 | Управление через `pg_ctl` (вне systemd); остановка/отключение `postgresql-custom.service`; `postgresql_ping` после рестарта |
| 1.4 | Чтение `pg_config_changes` из Inventory `NEW_CONFIG` через AWX API; Custom Credential `AWX API (NEW_CONFIG)` |
