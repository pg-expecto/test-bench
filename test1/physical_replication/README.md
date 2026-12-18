# physical_replication — плейбук развёртывания физической потоковой репликации PostgreSQL

Плейбук разворачивает **физическую потоковую репликацию** (streaming replication)
между двумя узлами кластера PostgreSQL: `master` → `slave` (standby).

Плейбук входит в состав тестового стенда `pg-expecto/test-bench` и оформлен по
принципам декомпозиции и атомарности, описанным в статьях:

- [Реализация декомпозиции и атомарности Ansible playbook для PostgreSQL DBA](https://dzen.ru/b/ayQgJrUiz3iErl1w)
- [Ключевые принципы атомарности и декомпозиции Ansible-сценариев](https://dzen.ru/a/ayQtGypcIQ4C7RzG)

## Назначение

Плейбук выполняет полный цикл настройки физической потоковой репликации:

1. **Предпроверки** — контроль исходного состояния master-узла: доступность
   кластера, `wal_level`, `max_wal_senders`, каталог данных, наличие и
   корректность роли репликации, чтение пароля из файла секрета.
2. **Настройка master** — применение `synchronous_commit` через `ALTER SYSTEM`,
   добавление репликационной строки в `pg_hba.conf`, создание физического
   replication slot.
3. **Инициализация slave** — переинициализация каталога данных при согласии,
   запись `.pgpass`, `pg_basebackup` от master, старт кластера в режиме standby.
4. **Контроль результата** — проверка состояния `streaming` в
   `pg_stat_replication` на master, режима recovery и LSN на slave,
   сверка `synchronous_commit` с параметрами Survey.

## Архитектура решения

```
+------------------+          +------------------+
|     psql1        |          |     psql2        |
|     (master)     |  WAL     |     (standby)    |
|                  | -------> |                  |
| sync_commit      | streaming| pg_basebackup    |
| pg_hba.conf      | slot     | standby.signal   |
| standby_slot     |          | primary_conninfo |
+------------------+          +------------------+
        ^                             ^
        |        Inventory            |
        +-------- "psql-nodes" -------+
```

Плейбук выполняется на всём Inventory `psql-nodes`, но каждая фаза срабатывает
только на назначенном узле по условию `inventory_hostname == master_node` или
`inventory_hostname == slave_node`. Дополнительного группирования инвентаря
не требуется.

## Структура каталога

```
test1/physical_replication/
├── physical_replication.yml              # плейбук (точка входа)
├── README.md
└── roles/
    └── postgresql_replication/
        ├── defaults/main.yml             # переменные по умолчанию (fallback)
        ├── meta/main.yml                 # зависимость community.postgresql
        └── tasks/
            ├── main.yml                  # точка входа роли
            ├── hosts.yml                 # этап 0: резолв имён узлов
            ├── check.yml                 # этап 1: предпроверки + секрет
            ├── master.yml                # этап 2: настройка master
            ├── slave.yml                 # этап 3: инициализация standby
            └── verify.yml                # этап 4: контроль репликации
```

## Предварительные условия

- Кластеры PostgreSQL установлены плейбуком
  [test_install](../test_install) на обоих узлах (Debian, PG 17,
  управление кластером через `pg_ctl`).
- Роль репликации (REPLICATION + LOGIN) создана плейбуком
  [new_roles](../new_roles) (`replication_role`); наличие и корректность
  проверяются плейбуком на `master_node`.
- Пароль роли репликации хранится на `master_node` в файле секрета
  `/etc/pg-roles-secrets/new_roles.pwd` (формируется плейбуком new_roles).
- Inventory `psql-nodes` содержит целевые узлы; Credential типа Machine
  (в стенде — `CMDB`) привязан к Job Template.

## Входные параметры (Survey AWX)

| Переменная | По умолчанию | Описание |
|---|---|---|
| `master_node` | — (required) | Имя master-узла из Inventory psql-nodes |
| `slave_node` | — (required) | Имя slave-узла из Inventory psql-nodes |
| `synchronous_commit` | `off` | Режим подтверждения коммитов: on / off / local / remote_apply |
| `pg_data_dir` | `/data/pg_data` | Каталог данных кластера (PGDATA) |
| `pg_wal_dir` | `/wal/pg_wal` | Каталог WAL (симлинк из PGDATA) |
| `pg_log_dir` | `/log/pg_log` | Каталог журналов кластера |
| `pg_bin_dir` | `/usr/lib/postgresql/17/bin` | Каталог утилит PostgreSQL |
| `pg_os_user` | `postgres` | ОС-пользователь кластера |
| `pg_os_user_home` | `/var/lib/postgresql` | Домашний каталог пользователя (.pgpass) |
| `pg_port` | `5432` | Порт PostgreSQL |

Служебные переменные (не Survey):

| Переменная | По умолчанию | Описание |
|---|---|---|
| `pg_manage_etc_hosts` | `true` | Поддержание блока записей узлов в /etc/hosts |
| `pg_secrets_file` | `/etc/pg-roles-secrets/new_roles.pwd` | Файл секрета с паролем роли репликации |
| `pg_replication_user` | `replication_role` | Имя роли репликации из new_roles |
| `pg_create_replication_slot` | `true` | Создание физического replication slot |
| `pg_replication_slot` | `standby_slot` | Имя слота |
| `pg_replication_auth_method` | `scram-sha-256` | Метод аутентификации в pg_hba.conf |
| `pg_reinit_slave` | `false` | Согласие на переинициализацию slave |
| `pg_replication_wait_retries` | `15` | Число попыток ожидания streaming |
| `pg_replication_wait_delay` | `2` | Пауза между попытками, сек |

## Логика работы по этапам

### Этап 0 — синхронизация записей /etc/hosts (`hosts.yml`)

Выполняется на **всех** узлах. Роль поддерживает в `/etc/hosts` помеченный
маркером блок `ANSIBLE MANAGED` с записями `<IP> <имя_узла>` для каждого узла
инвентаря. IP-адреса берутся из фактов `ansible_default_ipv4`, собранных при
запуске джобы, — ручной ввод адресов исключён, рассинхронизация невозможна.

- Механизм включается переменной `pg_manage_etc_hosts` (по умолчанию `true`).
- `blockinfile` с маркером идемпотентен: повторные прогоны обновляют блок,
  не трогая остальную часть файла.
- После записи блоков проверяется резолв всех имён через `getent hosts` —
  при сбое джоба падает с диагностикой до начала работ по репликации.
- В `postgresql.auto.conf` standby попадает `primary_conninfo` с именем узла,
  поэтому постоянная репликация тоже опирается на `/etc/hosts`, а не на
  одноразовый IP.

### Этап 1 — предпроверки и чтение секрета (`check.yml`)

Выполняется только на `master_node`:

1. Контроль обязательных параметров (`pg_replication_user`,
   `pg_synchronous_commit`) через `assert`.
2. Чтение файла секрета `pg_secrets_file` модулем `slurp`, декодирование из
   base64 и сохранение в факт `pg_replication_password` — обе задачи с
   `no_log: true`, значение не попадает в логи AWX.
3. Проверка доступности кластера через `postgresql_ping`.
4. Чтение фактических параметров из `pg_settings`: `wal_level` (требуется
   `replica` или `logical`), `max_wal_senders` (не меньше 1), сверка
   `data_directory` со значением Survey.
5. Проверка роли репликации по каталогу `pg_roles`: наличие, атрибуты
   REPLICATION + LOGIN. При отсутствии роли джоба падает с указанием
   выполнить new_roles.

### Этап 2 — настройка master-узла (`master.yml`)

Выполняется только на `master_node`:

1. Определение IP-адреса slave из фактов (для строки pg_hba.conf).
2. Применение `synchronous_commit` из Survey через
   `postgresql_alter_system` + `pg_ctl reload`.
3. Добавление строки `host replication <user> <slave_ip>/32` в
   `pg_hba.conf` модулем `postgresql_pg_hba` + reload.
4. Проверка корректности имени слота (только `a-z`, цифры, подчёркивания) и
   создание физического слота SQL-вызовом `pg_create_physical_replication_slot`,
   если слот с таким именем отсутствует.

### Этап 3 — инициализация slave-узла (`slave.yml`)

Выполняется только на `slave_node`:

1. Определение исходного состояния: проверяются `PG_VERSION` и
   `standby.signal` в `pg_data_dir`.
2. **Защита данных**: если на slave обнаружен кластер без `standby.signal`
   (возможно, действующий master), роль останавливается с диагностикой.
   Переинициализация допускается только при явном `pg_reinit_slave: true`
   (Extra Variables Job Template).
3. Блок переинициализации: остановка кластера (`pg_ctl stop -m fast`),
   удаление PGDATA и каталога WAL, пересоздание каталогов с правами
   `postgres:0700`.
4. Запись `.pgpass` с правами `0600` (пароль из факта master-узла,
   `no_log: true`).
5. `pg_basebackup` от master: `-X stream`, `-c fast`, `-R` (создаёт
   `standby.signal` и `primary_conninfo`/`primary_slot_name` в
   `postgresql.auto.conf`), подключение к заранее созданному слоту через `-S`.
   Пароль передаётся только через `PGPASSFILE`, в командной строке отсутствует.
6. Контроль `standby.signal`, запуск кластера как standby и ожидание
   готовности (до 60 сек).

### Этап 4 — контроль репликации (`verify.yml`)

1. На master: `pg_stat_replication` опрашивается в цикле до появления
   состояния `streaming` (до 30 сек).
2. На slave: `pg_is_in_recovery()` = true, фиксируется `pg_last_wal_replay_lsn()`.
3. На master: сверка фактического `synchronous_commit` из `pg_settings`
   со значением Survey.

## Идемпотентность

Повторный запуск плейбука безопасен:

- проверки этапов 0, 1 и 4 — только чтение и assert;
- `ALTER SYSTEM` перезапишет то же значение; строки pg_hba.conf и слот не
  дублируются;
- `pg_basebackup` пропускается, если на slave уже есть `PG_VERSION` +
  `standby.signal`.

Переинициализация slave выполняется только при явном согласии
(`pg_reinit_slave: true`) и только когда на slave обнаружен кластер без
`standby.signal`.

## Безопасность

- Пароль роли репликации не задаётся через Survey и не коммитится в Git —
  роль читает его из файла секрета на master_node.
- Задачи, работающие с паролем (чтение секрета, запись `.pgpass`), помечены
  `no_log: true` — значение маскируется в логах AWX.
- `.pgpass` создаётся с правами `0600` (libpq отказывается использовать файл
  с избыточными правами).
- Пароль не попадает в `postgresql.auto.conf` — standby читает его из
  `.pgpass` при каждом подключении к master.

## Запуск в AWX

1. **Job Template**: Inventory — `psql-nodes`, Credentials — `CMDB`
   (Machine) + credential пароля репликации, Playbook —
   `test1/physical_replication/physical_replication.yml`.
2. **Survey** — параметры из таблицы выше; `synchronous_commit` рекомендуется
   оформить как Multiple Choice (on / off / local / remote_apply), Default — `off`.
3. **Extra Variables**: по умолчанию пустые (`---`). Переменная
   `pg_reinit_slave: true` задаётся только для явной переинициализации slave;
   после успешного прогона значение следует вернуть к `---`.

## Проверка результата

На master (psql1), под пользователем postgres:

```sql
SELECT application_name, client_addr, state, sync_state,
       pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn) AS lag_bytes
FROM pg_stat_replication;
```

Ожидаемо: `state = streaming`, `sync_state = async` при
`synchronous_commit = off`, `lag_bytes` — единицы килобайт или ноль.

На slave (psql2):

```sql
SELECT pg_is_in_recovery(), pg_last_wal_replay_lsn();
```

Ожидаемо: `t` (recovery), LSN отстаёт от master не более чем на величину
накопленного WAL.

## Известные ограничения

- Перевод `synchronous_commit` в `on` требует дополнительной настройки
  `synchronous_standby_names` на master — роль этот параметр не изменяет;
  без него репликация останется асинхронной (`sync_state = async`).
- Replication slot удерживает WAL на master, пока существует. Если slave
  долго недоступен, WAL накапливается на master; при демонтаже slave слот
  следует удалить: `SELECT pg_drop_replication_slot('standby_slot');`.
- Блок в `/etc/hosts` управляется маркером `blockinfile`; дублирующие записи
  узлов вне блока (если есть) не контролируются.
- Плейбук рассчитан на два узла (master + slave); масштабирование на третий
  узел не предусмотрено и потребует доработки этапов 2–3.

## История отладки (что ловилось на стенде)

Зафиксированные на стенде отказы и их причины — полезны при разборе
собственных запусков:

| Job | Симптом | Причина и решение |
|---|---|---|
| 1262 | `skipping: no hosts matched` | В Inventory отсутствовала группа `psql-nodes`; плейбук `hosts:` — имя группы, а не инвентаря. Решение: создать группу в инвентаре |
| 1267 | `has no attribute 'rows'` | Модуль `postgresql_query` возвращает результат в `query_result` |
| 1267 (psql2) | «существует кластер без standby.signal» | Штатная защита от переинициализации; потребовалось `pg_reinit_slave: true` |
| 1277 | `'>=' not supported ... 'AnsibleUnsafeText'` | Сравнение строки с числом; приведение перенесено в assert (`\| int >= 1`) |
| 1282 | `missing required arguments: param` | Модуль `postgresql_alter_system` ожидает ключ `param` |
| 1282 | `could not translate host name "psql1"` | Отсутствие DNS-резолва коротких имён; решение — этап 0 (блок в /etc/hosts) |
| 1282 | `password file ... has group or world access` | `.pgpass` без прав 0600; исправлено добавлением `mode: "0600"` |
| 1296 | `conflicting action statements: copy, owner` | Ключи модуля вынесены на уровень задачи; исправлено выравнивание YAML |
| 1301 | — | Успешный запуск: репликация развёрнута, `failed=0` |
