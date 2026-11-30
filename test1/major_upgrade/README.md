# PostgreSQL major upgrade role (postgresql-upgrade)

Пошаговое мажорное обновление PostgreSQL (по умолчанию 15 -> 16) для группы
`psql_nodes`. Этапы запускаются по тегам, деструктивные шаги требуют явного
подтверждения.

## Этапы и теги

| Тег | Что делает | Деструктивно |
|---|---|---|
| `pre-checks` | Остановка старого кластера, `pg_upgrade --check`, место на диске | нет |
| `backup` | `pg_dumpall` в `/var/lib/postgresql/upgrade/backup` | нет |
| `install-new` | Пакеты новой версии, удаление авто-созданного кластера | нет |
| `migrate` | `pg_upgrade --copy/--link` или dump/restore | да |
| `switchover` | Перенос конфигов, запуск, `ALTER EXTENSION`, `ANALYZE` | да |
| `rollback` | Только явный запуск: `tags: rollback` | да |

Деструктивные этапы (`migrate`, `switchover`, `rollback`) выполняются только
с extra var `pg_upgrade_confirm: true`.

## Запуск в AWX

Job Template: `major_upgrade-postgresql-github`, проект
`test-bench-major_upgrade-GitHub`, инвентарь `psql-nodes` (группа
`psql_nodes`, хосты `psql1`, `psql2`), плейбук
`test1/major_upgrade/playbook-upgrade.yml`.

Порядок на одном хосте (Limit = имя хоста, например `psql1`):

| # | Tags | Extra Variables |
|---|---|---|
| 1 | `pre-checks` | — |
| 2 | `backup,install-new` | — |
| 3 | `migrate,switchover` | `pg_upgrade_confirm: true` |
| 4 (аварийный) | `rollback` | `pg_upgrade_confirm: true` |

Реплики обновляются первыми, мастер — последним. `serial: 1` в плейбуке
не даёт задеть два сервера одновременно.

## Примечания

- AWX не читает `requirements.yml` из подкаталогов проекта, поэтому копия
  файла лежит рядом с ролью — для запусков вне AWX.
- Инвентарь в `inventory/` нужен только для ручных запусков с командной
  строки; в AWX используется инвентарь `psql-nodes`.
