# test1/major_upgrade — мажорное обновление PostgreSQL

Роль `postgresql-upgrade` для поэтапного мажорного обновления PostgreSQL (15 → 16 по умолчанию)
на группе `psql_nodes` инвентаря AWX `psql-nodes` (хосты `psql1`, `psql2`).

## Этапы и теги

| Тег | Файл | Что делает | Деструктивно |
|---|---|---|---|
| `pre-checks` (алиас `upgrade-check`) | `pre_checks.yml` | Проверка пакетов, места на диске, `pg_upgrade --check` с кратким стоп/стартом старого кластера | нет |
| `backup` | `backup.yml` | Полный логический дамп `pg_dumpall` в `/var/lib/postgresql/upgrade/backup` | нет |
| `install-new` | `install_new_binaries.yml` | Пакеты новой версии с `create_main_cluster = false` | нет |
| `migrate` | `migrate.yml` | `pg_upgrade --copy/--link` или dump/restore; повторный `--check` перед миграцией | да |
| `switchover` | `switchover.yml` | Перенос конфигов, запуск нового кластера, `ALTER EXTENSION`, `vacuumdb --analyze-in-stages` | да |
| `rollback` (тег `never`) | `rollback.yml` | Откат: в `copy` — просто старт старого кластера; в `link` — пересоздание и восстановление из дампа | да |

Этапы `migrate`, `switchover` и `rollback` требуют extra variable `pg_upgrade_confirm: true`.

## Запуск в AWX

Проект: `test-bench-major_upgrade-GitHub` (ветка `main`).
Шаблон: `major_upgrade-postgresql-github`, плейбук `test1/major_upgrade/playbook-upgrade.yml`,
инвентарь `psql-nodes`.

Порядок прогонов для первого хоста (Limit = `psql1`):

1. Tags `pre-checks`
2. Tags `backup,install-new`
3. Tags `migrate,switchover`, Extra Variables `pg_upgrade_confirm: true`
4. Только при сбое: Tags `rollback`, `pg_upgrade_confirm: true`

Реплики обновляются первыми, мастер — последним. `serial: 1` в плейбуке не даёт обновлять два хоста сразу.

## Переменные

Основные — в `inventory/group_vars/psql_nodes.yml` и `defaults/main.yml` роли:
`pg_old_version`, `pg_new_version`, `pg_upgrade_mode` (`pg_upgrade` | `dump_restore`),
`pg_upgrade_transfer_mode` (`copy` | `link`), `pg_upgrade_confirm`, `pg_extensions_to_update`.

## Примечания

- AWX не читает `requirements.yml` из подкаталогов проекта — файл продублирован внутри `major_upgrade`
  и совпадает с корневым `collections/requirements.yml`.
- В режиме `link` после миграции старый кластер непригоден для запуска; откат возможен только
  восстановлением из дампа. В режиме `copy` откат — простой старт старого кластера.
- Режим `dump_restore` инициализирует новый кластер через `initdb`, восстанавливает дамп на
  временном порту и переключает systemd-сервис на новую версию.
