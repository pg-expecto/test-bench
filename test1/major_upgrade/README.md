# Major PostgreSQL upgrade (Ansible role)

Обновление кластера PostgreSQL с {{ pg_old_version }} на {{ pg_new_version }}
через pg_upgrade. Этапы разделены тегами, деструктивные шаги защищены флагом
`pg_upgrade_confirm`.

## Инвентарь

Группа `psql_nodes` (в AWX используется инвентарь `psql-nodes`, hosts.ini — для ручных запусков).

## Переменные

Основные: `pg_old_version`, `pg_new_version`, `pg_new_packages`,
`pg_upgrade_transfer_mode` (copy|link), `pg_upgrade_dir`, `pg_upgrade_confirm`.

## Запуск в AWX (Job Template: major_upgrade-postgresql-github)

| # | Limit | Tags | Extra Variables | Этап |
|---|-------|------|-----------------|------|
| 1 | `psql2` | `backup` | — | Логический дамп в `{{ pg_upgrade_dir }}/backup` |
| 2 | `psql2` | `install-new` | — | Установка пакетов новой версии |
| 3 | `psql2` | `pre-checks` | — | `pg_upgrade --check`, совместимость |
| 4 | `psql2` | `migrate,switchover` | `pg_upgrade_confirm: true` | Миграция и переключение |

Этап `rollback` (`pg_upgrade_confirm: true`) — только при сбое.

## Замечания

- Реплики обновляются первыми, мастер — последним.
- В режиме `copy` требуется свободное место ~ размер кластера.
- В режиме `link` откат без дампа невозможен.
