# pg_major_upgrade_replication_scenario2

Ansible-роль для мажорного обновления кластера репликации PostgreSQL методом **Blue/Green с логической репликацией** (сценарий 2). Кластер PostgreSQL 17 (primary + физический standby) переводится на PostgreSQL 18 без даунтайма записи: green-кластер новой версии создаётся рядом, синхронизируется логической репликацией, после чего выполняется переключение (cutover).

Роль проверена полным сквозным прогоном на тестовом стенде (Ubuntu, PostgreSQL 17 → 18, AWX/Ansible Tower).

## Архитектура

Схема co-located: blue-primary и green-primary работают на одном узле (`psql1`), standby — на втором (`psql2`).

| Роль | Узел | Порт | Версия | Каталог данных |
|---|---|---|---|---|
| Blue-primary | psql1 | 5432 | 17 | `/data/pg_data` (определяется через `SHOW data_directory`) |
| Blue-standby | psql2 | 5432 | 17 | `/data/pg_data` |
| Green-primary | psql1 | 5433 | 18 | `/var/lib/postgresql/18/main` |
| Green-standby | psql2 | 5433 | 18 | `/var/lib/postgresql/18/main` |

Логическая репликация blue → green: публикация `FOR ALL TABLES` на blue, подписка на green, начальная синхронизация через copy_data. После cutover green-primary продолжает обслуживать green-standby уже **физической** репликацией (создаётся заново через `pg_basebackup -R`).

## Blue — действующий (старый) кластер, Green — новый

Blue/Green — модель обновления, заимствованная из деплоя приложений: **blue** — текущая, работающая конфигурация; **green** — новая, которая строится рядом, догоняет данные, а затем «перехватывает» трафик (в нашем случае — cutover). В сценарии мажорного обновления PostgreSQL это транслируется так:

| | Blue | Green |
|---|---|---|
| Версия | PostgreSQL **17.12** (старая) | PostgreSQL **18.7** (новая) |
| Роль | Primary + физический standby | Отдельный кластер, созданный с нуля |
| Primary узел | psql1, порт 5432 | psql1, порт 5433 |
| Standby узел | psql2 (192.168.0.108) | нет — после cutover на psql2 будет развёрнут standby от green |
| Каталог данных | `/data/pg_data` | `pg_green_data` (пересоздаётся каждый прогон) |
| Как получен | Существующий кластер, был до сценария | initdb (ветка B) или pg_basebackup + pg_createsubscriber (ветка A) |

## Почему green-primary — на psql1, а не на psql2

Это следствие выбранной архитектуры **co-located** — ключевой точки сценария 2. Оба кластера (blue и green) живут на одном узле psql1, потому что:

1. **Направление репликации** — логическая подписка всегда подключается «к издателю». Green подписывается на blue (`CREATE SUBSCRIPTION ... PUBLICATION upgrade_pub` на green читает слот на blue), поэтому green обязан видеть blue. На psql1 blue-primary, значит, green рядом с ним — и оба хода по `127.0.0.1`, без сети между узлами.
2. **Смена направления после cutover** — после переключения green становится primary, и физический standby на psql2 пересоздаётся уже от green (фаза rebuild_standby). Направление физической репликации разворачивается, но оба primaries исторически живут на psql1 — так перестройка standby остаётся простым pg_basebackup с узла на узел.
3. **Порты вместо узлов** — различие blue/green на одном хосте реализовано портами: 5432 (blue) и 5433 (green). Именно поэтому так важна задача «Порт green свободен перед пересозданием» из секции 0c — конфликт портов это тот самый класс сбоя зомби-постмастера из Job 1928.

## Как это выражено в роли и подтверждено логами

- Гейт `pg_is_green_master | bool` — фаза green_prepare исполняется только там, где определена переменная `pg_green_master`; по логам джоб это psql1 (`skipping: [psql2]` во всех green-задачах, `ok: [psql1]`).
- `pg_blue_master` / `pg_blue_port` — адресуют действующий primary: все задачи публикации, pg_hba и запросов идут `delegate_to: "{{ pg_blue_master }}"` на порт 5432.
- Проверки вручную это тоже подтвердили: `psql -p 5432` на psql1 — сервер 17.12 (blue), там же `pg_stat_replication` показал walreceiver с 192.168.0.108 (standby на psql2); `psql -p 5433` — сервер 18.7 (green), там живёт подписка `upgrade_sub`.

То есть мнемоника простая: **blue — то, что обновляем (старое, работает сейчас); green — то, на что переключаемся (новое, строится); green всегда на порту 5433 того же узла, что и blue-primary**. Сами имена узлов psql1/psql2 — лишь текущая физика стенда; после cutover «действующим» станет green, а «запасным» — его свежепостроенный standby на psql2.


## Фазы пайплайна

Порядок фаз и их содержание:

1. **prepare_blue** (blue-primary) — перевод blue в режим издателя: `wal_level = logical`, `max_replication_slots ≥ 4`, `max_wal_senders ≥ 4` через `ALTER SYSTEM`, при необходимости — перезапуск и ожидание восстановления streaming-репликации standby. Идемпотентно: при уже настроенном blue перезапуска не происходит.
2. **preflight** (оба узла) — контроль бинарников PG 18, версии и streaming blue, списка расширений, отсутствие активных DDL, измерение размера blue-кластера и проверка свободного места под green.
3. **preflight_obstacles** (blue) — проверка фундаментальных препятствий логической репликации **до** пересоздания green: таблицы без PRIMARY KEY и без `REPLICA IDENTITY FULL` (а также с `REPLICA IDENTITY NOTHING`) и наличие large objects (`pg_largeobject_metadata`). При обнаружении — отчёт в Output и fail прогона до затрат на начальную синхронизацию.
4. **green_prepare** (psql1) — снятие остаточного read-only с blue (автооткат предыдущего прогона), пересоздание каталога green, `initdb` PG 18, перенос схемы через `pg_dump --schema-only` (`--no-publications`), пересоздание публикации `upgrade_pub` в канонической форме `FOR ALL TABLES`, роль replicator и pg_hba для логической репликации.
5. **logical_replication** (psql1) — создание подписки `upgrade_sub`, ожидание завершения начальной синхронизации всех таблиц (`pg_subscription_rel.srsubstate = 'r'`).
6. **lag_monitor** (psql1/psql2) — барьер завершённости синхронизации, отчёт по таблицам подписки, расчёт лага на blue (`pg_current_wal_lsn()` − `latest_end_lsn`) и сравнение с порогом `pg_max_lag_bytes`.
7. **freeze_blue** (blue) — перевод blue в read-only (`default_transaction_read_only = on`) и барьер завершения пишущих клиентских сессий (`backend_type = 'client backend'`, walsender-ы исключены) до барьера.
8. **cutover** — fail-fast барьеры (подписка активна, `srsubstate = r`, PK/replica identity), барьер пишущих сессий, финальная проверка лага, выравнивание последовательностей blue → green (`setval` — pg_dump не переносит `last_value`), DROP подписки и публикации, снятие read-only с blue, штатная остановка blue-primary и blue-standby, опциональный port swap green на порт 5432.
9. **rebuild_standby** (psql2) — `pg_basebackup -R` от нового green-primary, запуск green-standby, подтверждение streaming-репликации.
10. **verify** — контроль результата: версия 18, green-primary не в recovery, таблицы и данные на месте, физическая репликация активна, standby в recovery.
11. **summary** — запись `summary.info` с итогами прогона.

## Требования

- Ansible 2.10+ (использование в AWX/Tower проверено); делегирование задач между узлами (`delegate_to`), `become` для root-операций.
- Целевые узлы: Ubuntu с установленным PG 18 (роль `postgresql` из состава тестового стенда ставит бинарники, кластер не автосоздаётся — `create_main_cluster = false`).
- Blue-кластер PG 17 c физическим standby в streaming.
- Наличие пользователя репликации (создаётся ролью) и пароля в переменных (Ansible Vault / AWX credentials).
- Свободное место под green-кластер на обеих файловых системах (рассчитывается из фактического размера blue).

## Переменные роли

Основные переменные (`defaults` и `group_vars`):

| Переменная | Назначение |
|---|---|
| `pg_old_version` / `pg_new_version` | Мажорные версии blue (17) и green (18) |
| `pg_old_bindir` / `pg_new_bindir` | Каталоги бинарников, напр. `/usr/lib/postgresql/17/bin` и `/usr/lib/postgresql/18/bin` |
| `pg_os_user` | Системный пользователь PostgreSQL (`postgres`) |
| `pg_blue_port` / `pg_green_port` | Порты blue (5432) и green (5433) |
| `pg_blue_data` | Каталог данных blue; **определяется автоматически** через `SHOW data_directory` и переопределяет значение из `group_vars` |
| `pg_green_data` | Каталог данных green |
| `pg_green_log` | Каталог логов green (создаётся на обоих узлах) |
| `pg_subscription_name` | Имя логической подписки (`upgrade_sub`) |
| `pg_publication_name` | Имя публикации (`upgrade_pub`) |
| `pg_replication_user` / `pg_replication_password` | Учётные данные логической репликации |
| `pg_max_lag_bytes` | Порог лага репликации перед freeze/cutover, байт |
| `pg_replication_wait_retries` / `pg_replication_wait_delay` | Параметры циклов ожидания синхронизации и streaming |
| `pg_start_stop_timeout` | Таймаут `pg_ctl start/stop/restart`, сек |
| `pg_port_swap` | `true` — green переезжает на порт 5432 после остановки blue; `false` — green остаётся на 5433 |
| `pg_backup`, `WORKDIR` | Каталог артефактов и рабочая директория для логов pg_basebackup |

Факты-гейты (устанавливаются preflight-фазой): `pg_is_blue_master`, `pg_is_blue_standby`, `pg_is_green_master`, `pg_is_green_standby`.

## Структура роли

```text
pg_major_upgrade_replication_scenario2/
└── roles/
    └── pg_major_upgrade_logical/
        ├── defaults/
        │   └── main.yml
        ├── tasks/
        │   ├── main.yml                  # порядок фаз
        │   ├── preflight.yml
        │   ├── preflight_obstacles.yml   # PK/replica identity, large objects
        │   ├── prepare_blue.yml
        │   ├── green_prepare.yml
        │   ├── logical_replication.yml
        │   ├── lag_monitor.yml
        │   ├── freeze_blue.yml
        │   ├── cutover.yml
        │   ├── rebuild_standby.yml
        │   ├── verify.yml
        │   └── summary.yml
        └── ...
```

## Ключевые проектные решения

- **Барьер пишущих сессий учитывает walsender-ы.** Физический и логический walsender всегда находятся в `state = 'active'` с запросом `START_REPLICATION` — фильтр по одному `state`/`query` стабильно считал их «пишущими сессиями», и цикл ожидания всегда падал на лимите. Исправление: `backend_type = 'client backend'` — считаются только клиентские сессии.
- **Лаг считается на blue.** `latest_end_lsn` читается на green (позиция, до которой apply дошёл), но `pg_current_wal_lsn()` должен измеряться на том же кластере, что даёт второй аргумент разности. Разнобоёк узлов делает проверку бессодержательной.
- **Отсутствие строки подписки в `pg_stat_subscription` — отказ проверки, а не «лаг = 0»** (ловушка, маскирующая недоступность apply-воркера как успешный лаг).
- **Критерий лага — порог, а не ноль:** blue непрерывно генерирует фоновый WAL (autovacuum, контрольные точки), ноль недостижим.
- **`ALTER SYSTEM` — всегда отдельный вызов psql:** объединение с другим оператором в одном `-c` образует транзакционный блок и падает с `cannot run inside a transaction block`.
- **Read-only как состояние с самолечением:** freeze_blue устанавливает `default_transaction_read_only = on` и не снимает его при аварийном обрыве прогона; green_prepare в начале каждого прогона снимает параметр (идемпотентно). После успешного cutover read-only с blue не восстанавливается — blue останавливается и выводится из эксплуатации.
- **Выравнивание последовательностей перед cutover:** `pg_dump --schema-only` не переносит `last_value`; без `setval` первый INSERT на green падает на конфликте PK со скопированными строками.
- **DROP подписки, а не DISABLE:** DISABLE сохраняет репликационный слот на blue, и blue продолжает удерживать WAL.
- **Барьер PK/replica identity исполняется на blue:** публикация живёт на blue; на green `pg_publication_tables` пуст, и проверка проходила бы впустую при любом состоянии таблиц. Для сопоставления со строками представления используется JOIN по имени схемы/таблицы — колонки `relid` у `pg_publication_tables` нет.
- **Early-fail preflight_obstacles:** несовместимые с логической репликацией объекты останавливают прогон до затрат на пересоздание green и начальную синхронизацию. Дубликат PK-барьера в cutover оставлен сознательно как страховка перед переключением.

## Идемпотентность и границы применимости

- Прогоны до cutover идемпотентны: повторный запуск пересоздаёт green и синхронизацию заново; параметры blue не «донастраиваются» без необходимости; остаточный read-only снимается автоматически.
- Сценарий **одноразовый**: после успешного cutover blue остановлен по дизайну, и повторный запуск шаблона падает на preflight («blue не отвечает») — это ожидаемое поведение, а не дефект. Для повторного цикла пересоздайте blue-кластер (роль физической репликации тестового стенда) и наполните его тестовыми данными.
- Port swap по умолчанию выключен: green остаётся на 5433. При `pg_port_swap=true` green перезапускается на 5432, а green-standby строится уже под итоговый порт.

## Ограничения логической репликации, проверяемые ролью

| Препятствие | Проверка | Последствие без проверки |
|---|---|---|
| Таблица без PK и без `REPLICA IDENTITY FULL` | preflight_obstacles + барьер cutover | UPDATE/DELETE не реплицируются, данные green расходятся с blue |
| `REPLICA IDENTITY NOTHING` | preflight_obstacles | UPDATE/DELETE блокируются декодированием на publisher |
| Large objects (`pg_largeobject_metadata`) | preflight_obstacles | LO не переносятся логической репликацией — потеря данных при cutover |
| Лаг репликации | lag_monitor + барьер cutover | Потеря транзакций при переключении |
| Активные пишущие сессии | барьер freeze/cutover | Потеря записи при read-only и остановке blue |
| Незавершённая начальная синхронизация | барьеры logical_replication/cutover | Cutover при неполных данных |

## Тестирование

Сквозной сценарий проверен на стенде из двух узлов (co-located blue/green primary + standby):

- полный прогон без сбоев: prepare_blue → preflight (включая obstacles) → green_prepare → logical_replication (`srsubstate = r`) → lag_monitor → freeze_blue → cutover → rebuild_standby → verify;
- verify: PostgreSQL 18 на новом primary (`pg_is_in_recovery = false`), таблицы и данные на месте, green-standby в streaming (`pg_stat_replication`), standby в recovery;
- итоговое состояние подтверждено процессами ОС: на primary — `walsender replicator ... streaming`, на standby — `startup recovering` + `walreceiver streaming`.

## Лицензия

Проект тестового стенда; детали см. в корневом LICENSE репозитория.


